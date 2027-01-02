import ChatOSCore
import Darwin
import Foundation

struct ProjectTransportReply: Sendable {
    let code: Int
    let stdout: Data
    let stderr: Data

    static func failure(_ message: String) -> Self {
        .init(code: 128, stdout: Data(), stderr: Data(("ChatOS: " + message + "\n").utf8))
    }
    static let rejected = failure("Operation outside the approved command scope. Not executed.")
    static let gitFailed = failure("Desktop Git could not read the approved origin. Check transport and authentication.")
}

// A shell may handle a failed subcommand and exit 0. Preserve both facts
// without recording the command, credentials or payload.
final class ProjectConnectionResults: @unchecked Sendable {
    private let lock = NSLock()
    private var recent = [NativeJSONValue]()
    private var count = 0

    func record(_ operation: String, exit: Int?) {
        lock.withLock {
            count += 1
            if recent.count == 24 { recent.removeFirst() }
            recent.append(.object([
                "operation": .string(operation),
                "exit_code": exit.map { .number(Double($0)) } ?? .null
            ]))
        }
    }

    var snapshot: NativeJSONValue {
        lock.withLock { .object(["total": .number(Double(count)), "recent": .array(recent)]) }
    }
}

/// One invocation, one target. The socket consumes an operation and raw stdin,
/// never local paths, SSH options, private keys or Git helper configuration.
struct ProjectCommandTransport: Sendable {
    typealias SSH = @Sendable (String, FileHandle, NativeProcessController) throws -> ProjectTransportReply
    let git: ProjectGitTransport?
    let ssh: SSH?

    static func remote(_ draft: RemoteConnectionDraft) -> SSH {
        { command, input, controller in
            try NativeOpenSSHClient.withCommandRuntime(draft: draft) { runtime in
                let result = try NativeOpenSSHClient.run(
                    executable: "/usr/bin/ssh",
                    arguments: ["-F", runtime.config.path, "-oStrictHostKeyChecking=yes", "-T", "chatos-target", command],
                    environment: runtime.environment, input: nil,
                    timeout: TimeInterval(NativeMCPTerminalStore.maximumWaitMilliseconds) / 1000,
                    maximumCapturedBytes: 16 * 1024 * 1024, controller: controller, inputFile: input)
                if result.timedOut || result.outputDiscarded {
                    return .failure("SSH result incomplete. Check the remote state before retrying.")
                }
                return .init(code: result.exitCode, stdout: result.stdout, stderr: result.stderr)
            }
        }
    }

    func listen(results: ProjectConnectionResults) throws -> ProjectCommandSocket {
        try ProjectCommandSocket(name: "task") { fd, controller in
            var on: Int32 = 1
            guard fcntl(fd, F_SETFL, 0) == 0, setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4) == 0 else { return }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
            let result: ProjectTransportReply
            do {
                result = try dispatch(input: handle, controller: controller, results: results)
            } catch {
                result = .failure("Transport interrupted. Result unknown. Verify the destination before retrying.")
            }
            let header = "\(result.code) \(result.stdout.count) \(result.stderr.count)\n"
            try? handle.write(contentsOf: Data(header.utf8) + result.stdout + result.stderr)
        }
    }

    private func dispatch(input: FileHandle, controller: NativeProcessController,
                          results: ProjectConnectionResults) throws -> ProjectTransportReply {
        func read(_ length: Int) throws -> Data {
            var data = Data()
            while data.count < length {
                guard let chunk = try input.read(upToCount: length - data.count), !chunk.isEmpty else {
                    throw POSIXError(.ECONNRESET)
                }
                data += chunk
            }
            return data
        }
        let length = try read(4).reduce(0) { $0 * 256 + Int($1) }
        guard length > 0, length <= 256 * 1024, let frame = String(data: try read(length), encoding: .utf8) else {
            return .rejected
        }
        let args = frame.components(separatedBy: "\0")
        try controller.throwIfCancelled()
        var exit: Int?
        guard let operation = args.first, ["ssh", "ls-remote", "push"].contains(operation) else { return .rejected }
        defer { results.record(operation, exit: exit) }
        let reply: ProjectTransportReply
        switch operation {
        case "ssh":
            guard let ssh, args.count == 2, !args[1].isEmpty,
                  !NativeMCPRemoteConnectionController.isDangerous(args[1]) else { return .rejected }
            reply = try ssh(args[1], input, controller)
        case "ls-remote", "push":
            guard let git else { return .rejected }
            reply = try git.run(args, input: input, controller: controller)
        default: return .rejected
        }
        exit = reply.code
        return reply
    }

    func install(at scratch: URL, socket: String, environment: inout [String: String]) throws {
        let bin = scratch.appendingPathComponent("transport")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
        func install(_ name: String, _ program: String) throws {
            let url = bin.appendingPathComponent(name)
            try program.write(to: url, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        }
        try install("request", Self.client)
        if ssh != nil {
            try install("ssh", Self.sshWrapper)
            environment["CHATOS_SSH_ALIAS"] = "chatos-target"
        }
        if let git {
            try install("git", Self.gitWrapper)
            environment["CHATOS_PROJECT_ORIGIN"] = git.origin
            environment["CHATOS_PUSH_BRANCH"] = git.pushBranch
            environment["CHATOS_REAL_GIT"] = ["/Applications/Xcode.app/Contents/Developer/usr/bin/git",
                "/Library/Developer/CommandLineTools/usr/bin/git", "/usr/bin/git"].first {
                    FileManager.default.isExecutableFile(atPath: $0)
                }
        }
        environment["CHATOS_COMMAND_SOCKET"] = socket
        environment["PATH"] = bin.path + ":" + (environment["PATH"] ?? "")
    }

    // The client runs inside the sandbox and is untrusted. All capabilities
    // and destination checks live above in the native broker.
    private static let client = #"""
    #!/usr/bin/perl
    use strict;
    use Socket;
    socket(my $s, AF_UNIX, SOCK_STREAM, 0) or die "socket: $!";
    connect($s, sockaddr_un($ENV{CHATOS_COMMAND_SOCKET})) or die "ChatOS transport unavailable";
    sub sendall {
        my ($data) = @_;
        for (my $n = 0; $n < length($data); ) {
            my $written = syswrite($s, $data, length($data)-$n, $n) or die "transport write failed";
            $n += $written;
        }
    }
    my $args = join("\0", @ARGV);
    sendall(pack("N", length($args)).$args);
    my $in = "";
    vec($in, fileno($s), 1) = 1;
    vec($in, fileno(STDIN), 1) = 1;
    while (1) {
        my $ready = $in;
        select($ready, undef, undef, undef) or die "socket unavailable";
        last if vec($ready, fileno($s), 1);
        my $n = sysread(STDIN, my $chunk, 65536);
        die "stdin read failed" unless defined $n;
        last unless $n;
        sendall($chunk);
    }
    shutdown($s, 1);
    my $header = <$s>;
    die "ChatOS operation not confirmed" unless defined($header) && $header =~ /^(\d+) (\d+) (\d+)\n$/;
    my ($status, $out, $err) = ($1, $2, $3);
    sub copyout {
        my ($fh, $size) = @_;
        while ($size) {
            my $n = read($s, my $data, $size > 65536 ? 65536 : $size) or die "incomplete result";
            print $fh $data;
            $size -= $n;
        }
    }
    copyout(\*STDOUT, $out);
    copyout(\*STDERR, $err);
    exit($status);
    """#

    private static let sshWrapper = #"""
    #!/bin/zsh -f
    set -eu
    while (( $# )); do
      case "$1" in
        -T|-q|--) shift;;
        -n) exec </dev/null; shift;;
        -o) shift; opt=$1; shift; set -- "-o$opt" "$@";;
        -oBatchMode=yes|-oStrictHostKeyChecking=yes|-oConnectTimeout=<->) shift;;
        chatos-target) shift; exec "$0:h/request" ssh "$*";;
        *) print -u2 "Only the task's chatos-target SSH alias and noninteractive command options are supported"; exit 255;;
      esac
    done
    exit 255
    """#

    private static let gitWrapper = #"""
    #!/bin/zsh -f
    set -eu
    while [[ "${1:-}" == -C ]]; do cd -- "$2"; shift 2; done
    case "${1:-}" in
      ls-remote|push)
        op=$1; shift
        opts=()
        while (( $# )) && [[ "$1" == -* ]]; do
          if [[ "$1" == -- ]]; then shift; break; fi
          opts+=("$1"); shift
        done
        [[ "$1" == origin ]] || { print -u2 "Expected origin"; exit 128; }
        shift
        dest=$("$CHATOS_REAL_GIT" remote get-url --all origin)
        [[ "$dest" == "$CHATOS_PROJECT_ORIGIN" ]] || { print -u2 "Working copy origin differs from the approved project"; exit 128; }
        if [[ "$op" == ls-remote ]]; then exec "$0:h/request" ls-remote "$opts[@]" "$@" </dev/null; fi
        [[ $# == 1 && $#opts == 0 && -n "$CHATOS_PUSH_BRANCH" && "$("$CHATOS_REAL_GIT" remote get-url --push --all origin)" == "$dest" ]] ||
          { print -u2 "Push requires an approved branch, matching origin and a single refspec"; exit 128; }
        src=$1
        ref="refs/heads/$CHATOS_PUSH_BRANCH"
        if [[ "$src" == *:* ]]; then
          [[ "$src" == *:"$ref" || "$src" == *:"$CHATOS_PUSH_BRANCH" ]] || exit 128
          src=${src%%:*}
        elif [[ "$src" != "$CHATOS_PUSH_BRANCH" && "$src" != "$ref" ]]; then exit 128; fi
        sha=$("$CHATOS_REAL_GIT" rev-parse --verify --end-of-options "$src^{commit}")
        setopt pipefail
        print -r -- "$sha" | "$CHATOS_REAL_GIT" pack-objects --stdout --revs | "$0:h/request" push "$sha" "$ref"
        ;;
      *) exec "$CHATOS_REAL_GIT" "$@";;
    esac
    """#
}
