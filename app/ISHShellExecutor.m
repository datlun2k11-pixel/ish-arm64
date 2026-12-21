//
//  ISHShellExecutor.m
//  iSH
//
//  Shell execution implementation with line-by-line output and process completion
//

#import "ISHShellExecutor.h"
#import "AppDelegate.h"
#import "LinuxInterop.h"

#if !ISH_LINUX
#import <util.h>
#import <termios.h>
#endif

#include "kernel/init.h"
#include "kernel/calls.h"
#include "kernel/task.h"
#include "fs/devices.h"
#include "fs/real.h"

@interface ISHShellExecutor ()
+ (void)noteEvent:(NSString *)fmt, ... NS_FORMAT_FUNCTION(1, 2);
@end

#pragma mark - Result Implementation

@interface ISHShellExecutionResult ()
@property (nonatomic, readwrite) int exitCode;
@property (nonatomic, readwrite) int pid;
@property (nonatomic, readwrite) ISHShellExecutorError error;
@property (nonatomic, readwrite, copy) NSString *output;
@property (nonatomic, readwrite, copy) NSString *errorOutput;
@property (nonatomic, readwrite) NSTimeInterval duration;
@end

@implementation ISHShellExecutionResult
@end

#pragma mark - Execution Context

@interface ISHShellExecutionContext : NSObject {
    int _stdoutPipe[2];
    int _stderrPipe[2];
}
/// Master end of the stdout PTY (line-buffered guest output); -1 when the
/// pipe fallback is in use.
@property (nonatomic) int ptyMaster;
@property (nonatomic) int guestPid;
@property (nonatomic) NSDate *startTime;
@property (nonatomic, copy) ISHShellLineCallback lineCallback;
@property (nonatomic, copy) ISHShellCompletionCallback completion;
@property (nonatomic) NSMutableString *stdoutBuffer;
@property (nonatomic) NSMutableString *stderrBuffer;
@property (nonatomic) dispatch_semaphore_t waitSemaphore;
@property (nonatomic) ISHShellExecutionResult *result;
@property (atomic) BOOL isCompleted;
/// Outstanding pipe readers; completion fires when both drained (or on the
/// safety timeout), so fast commands never lose their tail output.
@property (atomic) NSInteger pendingReaders;
@property (nonatomic, copy) void (^finalizeBlock)(void);

- (int *)stdoutPipe;
- (int *)stderrPipe;
- (void)readerDidFinish;
- (void)finalize;

@end

@implementation ISHShellExecutionContext

- (int *)stdoutPipe {
    return _stdoutPipe;
}

- (int *)stderrPipe {
    return _stderrPipe;
}

- (instancetype)init {
    if (self = [super init]) {
        _stdoutBuffer = [NSMutableString string];
        _stderrBuffer = [NSMutableString string];
        _stdoutPipe[0] = -1;
        _stdoutPipe[1] = -1;
        _stderrPipe[0] = -1;
        _stderrPipe[1] = -1;
        _ptyMaster = -1;
        _result = [[ISHShellExecutionResult alloc] init];
        _result.error = ISHShellExecutorErrorNone;
    }
    return self;
}

- (void)cleanup {
    if (_stdoutPipe[0] >= 0) close(_stdoutPipe[0]);
    if (_stdoutPipe[1] >= 0) close(_stdoutPipe[1]);
    if (_stderrPipe[0] >= 0) close(_stderrPipe[0]);
    if (_stderrPipe[1] >= 0) close(_stderrPipe[1]);
    _stdoutPipe[0] = _stdoutPipe[1] = -1;
    _stderrPipe[0] = _stderrPipe[1] = -1;
    if (_ptyMaster >= 0) close(_ptyMaster);
    _ptyMaster = -1;
}

- (void)dealloc {
    [self cleanup];
}

- (void)readerDidFinish {
    BOOL last = NO;
    @synchronized(self) {
        self.pendingReaders -= 1;
        last = (self.pendingReaders <= 0);
    }
    if (last && self.isCompleted) {
        [self finalize];
    }
}

/// Snapshot output once the readers are done (or the safety timeout fired),
/// then deliver completion exactly once. The block is armed by
/// processDidExit; this runs at most once.
- (void)finalize {
    void (^block)(void) = nil;
    @synchronized(self) {
        if (self.finalizeBlock == nil) {
            return;
        }
        block = self.finalizeBlock;
        self.finalizeBlock = nil;
    }
    [ISHShellExecutor noteEvent:@"finalize pid=%d out=%lu err=%lu", self.result.pid,
        (unsigned long)self.stdoutBuffer.length, (unsigned long)self.stderrBuffer.length];
    self.result.output = [self.stdoutBuffer copy];
    self.result.errorOutput = [self.stderrBuffer copy];
    [self cleanup];
    if (block) { block(); }
}

@end

#pragma mark - Executor Implementation

@implementation ISHShellExecutor

static NSMutableDictionary<NSNumber *, ISHShellExecutionContext *> *_activeExecutions;
static dispatch_queue_t _readerQueue;
static dispatch_once_t _onceToken;

// Diagnostic ring buffer of executor lifecycle events (see +recentEvents).
static NSMutableArray<NSString *> *_recentEvents;

+ (void)noteEvent:(NSString *)fmt, ... NS_FORMAT_FUNCTION(1, 2) {
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSLog(@"[yoa-exec] %@", line);
    @synchronized(_recentEvents) {
        [_recentEvents addObject:[NSString stringWithFormat:@"@%.2f %@",
            [[NSDate date] timeIntervalSince1970], line]];
        while (_recentEvents.count > 64) [_recentEvents removeObjectAtIndex:0];
    }
}

+ (void)initialize {
    if (self == [ISHShellExecutor class]) {
        _recentEvents = [NSMutableArray array];
        _activeExecutions = [NSMutableDictionary dictionary];
        dispatch_once(&_onceToken, ^{
            _readerQueue = dispatch_queue_create("com.ish.shellexecutor.reader",
                                                 DISPATCH_QUEUE_CONCURRENT);
        });

        // Register for process exit notifications
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(processDidExit:)
                                                     name:ProcessExitedNotification
                                                   object:nil];
    }
}

#pragma mark - Public API

+ (int)executeCommand:(NSString *)command
         lineCallback:(ISHShellLineCallback)lineCallback
           completion:(ISHShellCompletionCallback)completion {
    return [self executeExecutable:@"/bin/sh"
                         arguments:@[@"-c", command]
                       environment:nil
                      lineCallback:lineCallback
                        completion:completion];
}

+ (int)executeExecutable:(NSString *)executable
               arguments:(NSArray<NSString *> *)arguments
             environment:(NSDictionary<NSString *, NSString *> *)environment
            lineCallback:(ISHShellLineCallback)lineCallback
              completion:(ISHShellCompletionCallback)completion {

    ISHShellExecutionContext *ctx = [[ISHShellExecutionContext alloc] init];
    ctx.lineCallback = lineCallback;
    ctx.completion = completion;
    ctx.startTime = [NSDate date];

    // Create pipes for stdout and stderr
    if (pipe([ctx stdoutPipe]) < 0 || pipe([ctx stderrPipe]) < 0) {
        NSLog(@"ISHShellExecutor: pipe() failed: %s", strerror(errno));
        [ctx cleanup];
        return ISHShellExecutorErrorProcessCreationFailed;
    }

    // Set read ends to non-blocking
    fcntl([ctx stdoutPipe][0], F_SETFL, O_NONBLOCK);
    fcntl([ctx stderrPipe][0], F_SETFL, O_NONBLOCK);

#if !ISH_LINUX
    // Prefer a PTY for stdout: a tty makes guest libc line-buffer, so
    // long-running commands stream output live; a pipe gets ~4KB stdio
    // buffering and only dumps everything at exit. Raw mode keeps LF as-is
    // (no ECHO, no ONLCR CR translation). Falls back to the pipe.
    BOOL usePty = NO;
    int pty_master = -1, pty_slave = -1;
    if (openpty(&pty_master, &pty_slave, NULL, NULL, NULL) == 0) {
        struct termios tio;
        if (tcgetattr(pty_slave, &tio) == 0) {
            cfmakeraw(&tio);
            tcsetattr(pty_slave, TCSANOW, &tio);
        }
        fcntl(pty_master, F_SETFL, O_NONBLOCK);
        ctx.ptyMaster = pty_master;
        usePty = YES;
        close([ctx stdoutPipe][0]);
        close([ctx stdoutPipe][1]);
        [ctx stdoutPipe][0] = [ctx stdoutPipe][1] = -1;
    }

    struct task *saved_current = current;

    // Create new process
    [ISHShellExecutor noteEvent:@"spawn-start cmd=%@", executable];
    int err = become_new_init_child();
    if (err < 0) {
        current = saved_current;
        [ctx cleanup];
        NSLog(@"ISHShellExecutor: become_new_init_child failed: %d", err);
        return ISHShellExecutorErrorProcessCreationFailed;
    }

    struct task *task = current;

    // Setup stdin as /dev/null
    struct fd *stdin_fd = adhoc_fd_create(&realfs_fdops);
    if (stdin_fd) {
        stdin_fd->real_fd = open("/dev/null", O_RDONLY);
        task->files->files[0] = stdin_fd;
    }

    // Setup stdout to the PTY slave (or the pipe fallback)
    struct fd *stdout_fd = adhoc_fd_create(&realfs_fdops);
    if (stdout_fd) {
        stdout_fd->real_fd = usePty ? dup(pty_slave) : dup([ctx stdoutPipe][1]);
        task->files->files[1] = stdout_fd;
    }
    if (usePty) {
        // The guest owns its dup now; drop the parent's slave end so the
        // master reader sees EOF when the process exits.
        close(pty_slave);
    }

    // Setup stderr to pipe
    struct fd *stderr_fd = adhoc_fd_create(&realfs_fdops);
    if (stderr_fd) {
        stderr_fd->real_fd = dup([ctx stderrPipe][1]);
        task->files->files[2] = stderr_fd;
    }

    // Close write ends in parent
    close([ctx stdoutPipe][1]);
    close([ctx stderrPipe][1]);
    [ctx stdoutPipe][1] = -1;
    [ctx stderrPipe][1] = -1;

    // Build argv (NUL-separated string)
    NSMutableArray<NSString *> *fullArgs = [NSMutableArray arrayWithObject:executable];
    if (arguments) {
        [fullArgs addObjectsFromArray:arguments];
    }

    char argv_buf[4096];
    size_t pos = 0;
    for (NSString *arg in fullArgs) {
        const char *str = arg.UTF8String;
        size_t len = strlen(str) + 1;
        if (pos + len + 1 >= sizeof(argv_buf)) {  // +1 for final NUL
            current = saved_current;
            [ctx cleanup];
            NSLog(@"ISHShellExecutor: argv too long");
            return ISHShellExecutorErrorExecFailed;
        }
        memcpy(argv_buf + pos, str, len);
        pos += len;
    }
    // Add final NUL terminator for double-NUL ending
    argv_buf[pos] = '\0';

    // Build envp
    NSMutableString *envp_str = [NSMutableString string];

    // Default environment
    [envp_str appendString:@"TERM=xterm-256color\0"];
    [envp_str appendString:@"HOME=/root\0"];
    [envp_str appendString:@"PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin\0"];
#if defined(GUEST_ARM64)
    [envp_str appendString:@"PYTHONMALLOC=malloc\0"];
#endif

    // Custom environment
    if (environment) {
        for (NSString *key in environment) {
            [envp_str appendFormat:@"%@=%@\0", key, environment[key]];
        }
    }

    // Add final NUL terminator for double-NUL ending
    [envp_str appendString:@"\0"];

    const char *envp = envp_str.UTF8String;

    // Execute
    err = do_execve(executable.UTF8String, fullArgs.count, argv_buf, envp);
    if (err < 0) {
        current = saved_current;
        [ctx cleanup];
        NSLog(@"ISHShellExecutor: do_execve failed: %d", err);
        return ISHShellExecutorErrorExecFailed;
    }

    // Get guest PID and start task. task_start spawns the host thread for
    // the guest process; it fails under host thread pressure, leaving a task
    // that would exist but never run (and never exit) - destroy it and
    // report, mirroring kernel/fork.c.
    ctx.guestPid = task->pid;
    ctx.result.pid = ctx.guestPid;
    int start_err = task_start(task);
    current = saved_current;
    if (start_err < 0) {
        lock(&pids_lock);
        task_destroy(task);
        unlock(&pids_lock);
        [ctx cleanup];
        @synchronized(_activeExecutions) {
            [_activeExecutions removeObjectForKey:@(ctx.guestPid)];
        }
        [ISHShellExecutor noteEvent:@"spawn-failed pid=%d start_err=%d (host thread pressure?)", ctx.guestPid, start_err];
        return ISHShellExecutorErrorProcessCreationFailed;
    }
    [ISHShellExecutor noteEvent:@"spawn-ok pid=%d cmd=%@", ctx.guestPid, executable];

    // Register context
    @synchronized(_activeExecutions) {
        _activeExecutions[@(ctx.guestPid)] = ctx;
    }

    // Start reader threads (armed before they run: a reader may finish and
    // decrement before the second one starts).
    ctx.pendingReaders = 2;
    [self startReaderForPipe:(usePty ? ctx.ptyMaster : [ctx stdoutPipe][0])
                     context:ctx isStdErr:NO];
    [self startReaderForPipe:[ctx stderrPipe][0] context:ctx isStdErr:YES];

    return ctx.guestPid;
#else
    // TODO: Linux implementation using linux_start_session
    [ctx cleanup];
    return ISHShellExecutorErrorProcessCreationFailed;
#endif
}

+ (ISHShellExecutionResult *)executeCommandSync:(NSString *)command
                                        timeout:(NSTimeInterval)timeout
                                   lineCallback:(ISHShellLineCallback)lineCallback
                                        onStart:(void(^)(int pid))onStart {

    ISHShellExecutionContext *ctx = [[ISHShellExecutionContext alloc] init];
    ctx.lineCallback = lineCallback;
    ctx.waitSemaphore = dispatch_semaphore_create(0);
    ctx.startTime = [NSDate date];

    __block ISHShellExecutionResult *result = nil;

    // Spawn on its own queue: do_execve/task_start take kernel locks, and a
    // wedged guest (see kernel/freeze_watch.h) would block this call forever.
    // Bail out after 10s with a clear error instead of hanging the caller;
    // the spawn attempt itself keeps running in the background.
    __block int pid = -1;
    dispatch_semaphore_t spawnSem = dispatch_semaphore_create(0);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        pid = [self executeCommand:command
                      lineCallback:lineCallback
                        completion:^(ISHShellExecutionResult *execResult) {
            result = execResult;
            dispatch_semaphore_signal(ctx.waitSemaphore);
        }];
        dispatch_semaphore_signal(spawnSem);
    });

    if (dispatch_semaphore_wait(spawnSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC))) != 0) {
        [ISHShellExecutor noteEvent:@"spawn-stuck cmd=%@ (guest kernel not responding)", command];
        result = [[ISHShellExecutionResult alloc] init];
        result.error = ISHShellExecutorErrorProcessCreationFailed;
        result.exitCode = -1;
        result.output = @"";
        result.errorOutput = @"guest kernel not responding: command never started";
        dispatch_async(dispatch_get_main_queue(), ^{
            if (onStart) onStart(-1);
        });
        return result;
    }

    if (pid < 0) {
        // Execution failed
        result = [[ISHShellExecutionResult alloc] init];
        result.error = (ISHShellExecutorError)pid;
        result.exitCode = -1;
        return result;
    }

    if (onStart) {
        onStart(pid);
    }

    // Wait for completion or timeout
    dispatch_time_t waitTime = timeout > 0
        ? dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))
        : DISPATCH_TIME_FOREVER;

    long waitResult = dispatch_semaphore_wait(ctx.waitSemaphore, waitTime);

    if (waitResult != 0) {
        // Timeout - kill the process
        [ISHShellExecutor noteEvent:@"sync-timeout pid=%d after %.0fs", pid, timeout];
        [self killProcess:pid withSignal:SIGKILL_];
        result = [[ISHShellExecutionResult alloc] init];
        result.error = ISHShellExecutorErrorTimeout;
        result.pid = pid;
        result.exitCode = -1;
        result.output = @"";
        result.errorOutput = @"";
    }

    return result;
}

+ (BOOL)killProcess:(int)pid withSignal:(int)signal {
    struct siginfo_ info = SIGINFO_NIL;
    lock(&pids_lock);
    struct task *task = pid_get_task((dword_t)pid);
    if (task) {
        send_signal(task, signal, info);
        [ISHShellExecutor noteEvent:@"kill pid=%d signal=%d", pid, signal];
    }
    unlock(&pids_lock);
    return task != NULL;
}

+ (NSArray<NSString *> *)recentEvents {
    @synchronized(_recentEvents) {
        return [_recentEvents copy];
    }
}

#pragma mark - Process Exit Handling

+ (void)processDidExit:(NSNotification *)notification {
    int pid = [notification.userInfo[@"pid"] intValue];
    int exitCode = [notification.userInfo[@"code"] intValue];

    ISHShellExecutionContext *ctx;
    @synchronized(_activeExecutions) {
        ctx = _activeExecutions[@(pid)];
        if (!ctx) return;
        [_activeExecutions removeObjectForKey:@(pid)];
    }

    if (ctx.isCompleted) return;
    ctx.isCompleted = YES;
    [ISHShellExecutor noteEvent:@"exit pid=%d code=%d", pid, exitCode];

    ctx.result.exitCode = exitCode;
    ctx.result.duration = -[ctx.startTime timeIntervalSinceNow];

    // Completion waits for the pipe readers to drain (fast commands write
    // their whole output microseconds before exiting; snapshotting earlier
    // lost it) and fires exactly once. The 2s dispatch_after is a safety
    // net for a reader stuck past EOF.
    ctx.finalizeBlock = ^{
        if (ctx.completion) {
            dispatch_async(dispatch_get_main_queue(), ^{
                ctx.completion(ctx.result);
            });
        }
        if (ctx.waitSemaphore) {
            dispatch_semaphore_signal(ctx.waitSemaphore);
        }
    };
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                   dispatch_get_main_queue(), ^{
        [ctx finalize];
    });
    if (ctx.pendingReaders <= 0) {
        [ctx finalize];
    }
}

#pragma mark - Pipe Reading

+ (void)startReaderForPipe:(int)fd context:(ISHShellExecutionContext *)ctx isStdErr:(BOOL)isStdErr {
    dispatch_async(_readerQueue, ^{
        [self readPipe:fd context:ctx isStdErr:isStdErr];
    });
}

+ (void)readPipe:(int)fd context:(ISHShellExecutionContext *)ctx isStdErr:(BOOL)isStdErr {
    char buffer[4096];
    NSMutableString *lineBuffer = [NSMutableString string];
    NSMutableString *outputBuffer = isStdErr ? ctx.stderrBuffer : ctx.stdoutBuffer;

    // EAGAIN polls after completion are capped so a reader cannot spin or
    // exit before draining data the child wrote right before exiting.
    int completedPolls = 0;

    while (YES) {
        ssize_t bytesRead = read(fd, buffer, sizeof(buffer) - 1);

        if (bytesRead > 0) {
            completedPolls = 0;
            buffer[bytesRead] = '\0';
            NSString *chunk = [[NSString alloc] initWithBytes:buffer
                                                       length:bytesRead
                                                     encoding:NSUTF8StringEncoding];
            if (!chunk) {
                // Fallback to Latin1 for binary data
                chunk = [[NSString alloc] initWithBytes:buffer
                                                 length:bytesRead
                                               encoding:NSISOLatin1StringEncoding];
            }

            [lineBuffer appendString:chunk];

            // Process complete lines
            [self processLines:lineBuffer
                       context:ctx
                  outputBuffer:outputBuffer
                      isStdErr:isStdErr];

        } else if (bytesRead == 0) {
            // EOF - pipe closed
            break;
        } else if (errno == EAGAIN || errno == EWOULDBLOCK) {
            // Keep draining after completion: the write end closes when the
            // child dies, so EOF arrives shortly; give it up to ~300ms.
            if (ctx.isCompleted && ++completedPolls > 30) {
                break;
            }
            usleep(10000); // 10ms
        } else {
            break;
        }
    }

    // Process any remaining partial line
    if (lineBuffer.length > 0) {
        @synchronized(outputBuffer) {
            [outputBuffer appendString:lineBuffer];
        }

        if (ctx.lineCallback) {
            dispatch_async(dispatch_get_main_queue(), ^{
                ctx.lineCallback([lineBuffer copy], isStdErr);
            });
        }
    }

    [ctx readerDidFinish];
}

+ (void)processLines:(NSMutableString *)lineBuffer
             context:(ISHShellExecutionContext *)ctx
        outputBuffer:(NSMutableString *)outputBuffer
            isStdErr:(BOOL)isStdErr {

    while (YES) {
        NSRange newlineRange = [lineBuffer rangeOfString:@"\n"];
        if (newlineRange.location == NSNotFound) {
            break;
        }

        // Extract line without newline
        NSString *line = [lineBuffer substringToIndex:newlineRange.location];

        // Remove processed line from buffer
        [lineBuffer deleteCharactersInRange:NSMakeRange(0, newlineRange.location + 1)];

        // Add to output buffer
        @synchronized(outputBuffer) {
            [outputBuffer appendString:line];
            [outputBuffer appendString:@"\n"];
        }

        // Call line callback
        if (ctx.lineCallback) {
            dispatch_async(dispatch_get_main_queue(), ^{
                ctx.lineCallback(line, isStdErr);
            });
        }
    }
}

@end
