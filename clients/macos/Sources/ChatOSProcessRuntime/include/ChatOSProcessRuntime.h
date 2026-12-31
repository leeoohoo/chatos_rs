#ifndef CHATOS_PROCESS_RUNTIME_H
#define CHATOS_PROCESS_RUNTIME_H

#include <stdint.h>
#include <sys/types.h>

/// Spawns one process in a new process group whose id is the child's pid.
/// The caller owns all supplied file descriptors and closes the child ends
/// after this function returns.
int chatos_spawn_process_group(
    const char *executable,
    char *const argv[],
    char *const envp[],
    const char *working_directory,
    int standard_input,
    int standard_output,
    int standard_error,
    pid_t *spawned_pid
);

/// Signals the complete plugin process group, including grandchildren.
int chatos_signal_process_group(pid_t group_id, int signal_number);

/// Reaps a child and returns a Process-compatible exit code. Signal exits are
/// reported as 128 + signal.
int chatos_reap_process(pid_t pid, int *exit_code);

/// Non-blocking child reap. did_exit is set to 1 when a child was reaped, or
/// when it was already reaped elsewhere; otherwise it remains 0.
int chatos_try_reap_process(pid_t pid, int *exit_code, int *did_exit);

/// Reads the kernel process start timestamp. The timestamp lets callers
/// distinguish a recorded child from a later process that reused the same pid.
int chatos_process_start_time(
    pid_t pid,
    uint64_t *seconds,
    uint64_t *microseconds
);

/// Returns 1 only when pid still identifies the recorded process, 0 when the
/// process is gone or the pid was reused, and a positive errno value on error.
int chatos_process_matches_start_time(
    pid_t pid,
    uint64_t seconds,
    uint64_t microseconds
);

/// Samples one process only when pid still has the expected kernel start timestamp. Physical
/// footprint is the kernel's pressure-aware resident footprint; CPU time is cumulative user plus
/// system time in nanoseconds. Returns ESRCH if the process exited or the pid was reused.
int chatos_process_resource_usage(
    pid_t pid,
    uint64_t expected_start_seconds,
    uint64_t expected_start_microseconds,
    uint64_t *physical_footprint_bytes,
    uint64_t *cpu_time_nanoseconds
);

/// Read-only legacy terminal recovery. No command text or environment is returned.
int chatos_orphan_groups(pid_t *leaders, int capacity);
int chatos_matches_legacy_terminal(pid_t leader, const char *home, const char *directory,
                                   const char *executable, const char *arguments_sha256);
/// Negative when descendants or sockets cannot be verified. Only TCP listeners are returned.
int chatos_terminal_group_ports(pid_t leader, uint16_t *ports, int capacity, int *members);

#endif
