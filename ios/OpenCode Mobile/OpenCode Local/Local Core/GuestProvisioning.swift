import Foundation

/// What the guest's opencode server should be, as the app chooses it for a new machine.
///
/// The password is the only secret here. It reaches the guest inside the seed's `user-data`, is
/// written to a root-only file there, and never appears in a command line, in the unit file or in
/// a log line the app or the guest prints.
nonisolated struct GuestServerSettings: Equatable, Sendable {
    /// Which server distribution the guest installs.
    nonisolated enum Flavour: String, CaseIterable, Codable, Sendable {
        /// The published opencode server: Node.js from the distro, then `opencode-ai` from npm.
        case official
        /// The Rust `ocd` build of opencode v2, fetched or built in the guest.
        case ocd

        /// The name the picker shows.
        var title: String {
            switch self {
            case .official: "opencode server"
            case .ocd: "ocd"
            }
        }

        /// What choosing it means, under the picker. The honest version: the two speak different
        /// protocols, so it is not only a matter of memory.
        var explanation: String {
            switch self {
            case .official:
                "The published server: Node.js, installed in the guest from npm. Speaks both the "
                    + "classic and /api protocols, and needs the most memory of the two."
            case .ocd:
                "A Rust build of the same server, a fraction of the memory. It speaks /api only, so "
                    + "a Connection Profile for it uses the v2 protocol."
            }
        }
    }

    /// Which server distribution the guest installs.
    var flavour: Flavour
    /// The guest port the server listens on.
    var port: Int
    /// Exported to the server as `OPENCODE_SERVER_PASSWORD`.
    var password: String
    /// Exported to the server as `OPENCODE_SERVER_USERNAME`.
    var username: String
    /// The `opencode.jsonc` the app writes into the guest at every start, or nil to leave whatever
    /// the image ships with alone.
    var configFile: String?
    /// For `.ocd`: an http(s) URL of a binary, or a command that installs one in the guest. Nil
    /// installs the published ocd release for the guest's platform. Ignored by `.official`.
    var ocdSource: String?

    /// The defaults describe a machine that works without further choices: the published server on
    /// port 4096, with the Basic Auth username opencode already uses.
    init(
        flavour: Flavour = .official,
        port: Int = GuestProvisioning.defaultPort,
        password: String,
        username: String = GuestProvisioning.defaultUsername,
        configFile: String? = nil,
        ocdSource: String? = nil
    ) {
        self.flavour = flavour
        self.port = port
        self.password = password
        self.username = username
        self.configFile = configFile
        self.ocdSource = ocdSource
    }
}

/// The cloud-init documents that turn a stock cloud image into an OpenCode Local guest: create an
/// `agent` account, then run one bootstrap that installs the server and starts it under systemd.
///
/// Both documents are text. They travel inside the FAT12 seed disk ``CloudInitSeed`` builds, which
/// the VM mounts read-only as a second disk. The guest answers on its serial console with
/// ``readyMarker``, ``stepMarker`` and ``failureMarker`` lines, which `GuestConsoleDecoder` reads.
nonisolated enum GuestProvisioning {
    /// The account the server runs as. cloud-init creates it; the bootstrap never runs as it.
    static let accountName = "agent"
    /// The line the guest writes to its serial console once the server answers.
    static let readyMarker = "OPENCODE-LOCAL-READY"
    /// The line the guest writes for each step, followed by what it is doing. `GuestConsoleDecoder`
    /// shows the rest of the line as the install's progress, so the words come from the guest.
    static let stepMarker = "OPENCODE-LOCAL-STEP"
    /// The line the guest writes when the bootstrap gives up, followed by `reason=...`.
    static let failureMarker = "OPENCODE-LOCAL-FAILED"
    /// The systemd unit that runs the server.
    static let unitName = "opencode-server"
    /// Where the bootstrap script is written on the guest. It stays on disk so a guest that never
    /// came up can be read back instead of guessed at.
    static let bootstrapPath = "/usr/local/sbin/opencode-local-bootstrap"
    /// The secrets file the unit reads, owned by root with mode 0600.
    static let environmentFilePath = "/etc/opencode-local/server.env"
    /// The record of what the bootstrap installed, kept across reruns.
    static let stateFilePath = "/etc/opencode-local/state"
    /// The serial console the app reads progress from.
    static let serialConsolePath = "/dev/ttyAMA0"
    /// The port the server listens on when the settings do not say otherwise.
    static let defaultPort = 4096
    /// The file the app's config editor edits, as the server's own account sees it.
    static func configPath(account: String) -> String {
        "/home/\(account)/.config/opencode/opencode.jsonc"
    }

    /// The Basic Auth username the server expects when the settings do not say otherwise.
    static let defaultUsername = "opencode"

    /// The marker the heredoc inside `runcmd` closes with.
    static let bootstrapTerminator = "OPENCODE_LOCAL_BOOTSTRAP"

    /// `meta-data`: the two fields NoCloud needs. A new instance id is what makes cloud-init run the
    /// per-instance modules, and so the bootstrap, once per machine.
    static func metaData(instanceID: String, hostname: String) -> String {
        [
            "# Written by OpenCode Mobile: one instance id per machine, so cloud-init runs its",
            "# per-instance modules, and this bootstrap, exactly once.",
            "instance-id: \(yamlString(instanceID))",
            "local-hostname: \(yamlString(hostname))",
        ].joined(separator: "\n") + "\n"
    }

    /// `user-data`: a `#cloud-config` document that creates the account, keeps cloud-init out of
    /// the way, and runs the bootstrap on first boot.
    static func userData(settings: GuestServerSettings) -> String {
        var lines = [
            "#cloud-config",
            "# Written by OpenCode Mobile for the OpenCode Local guest. Every new machine gets a new",
            "# seed, so this document is edited in the app, never in the guest.",
            "",
            "# cloud-init creates the account and runs the bootstrap and nothing else. Its own package",
            "# handling stays off: cloud-init would add its progress to the serial console the app",
            "# reads, and `package_reboot_if_required` can reboot the guest under the running app.",
            "package_update: false",
            "package_upgrade: false",
            "package_reboot_if_required: false",
            "",
            "# The app reaches the server over its forwarded port, so the guest takes no SSH logins.",
            "ssh_pwauth: false",
            "# Its host keys are made silently: the randomart cloud-init prints would otherwise be the",
            "# last thing on the serial console the app shows, in place of what the install is doing.",
            "ssh_quiet_keygen: true",
            "ssh:",
            "  emit_keys_to_console: false",
            "",
            "users:",
            "  # The distro's own user stays as the image made it; ours is added alongside.",
            "  - default",
            "  - name: \(yamlString(accountName))",
            "    gecos: \(yamlString("opencode server account"))",
            "    shell: \(yamlString("/bin/bash"))",
            "    lock_passwd: false",
            "    sudo: ALL=(ALL) NOPASSWD:ALL",
            "",
            "# runcmd runs once per instance, as root. The heredoc leaves the bootstrap on disk, so a",
            "# guest that never printed the ready marker can be read back where it stopped.",
            "runcmd:",
            "  - |",
        ]
        let block = [
            "set -eu",
            "cat > \(shellWord(bootstrapPath)) <<'\(bootstrapTerminator)'",
            bootstrapScript(settings: settings),
            bootstrapTerminator,
            "chmod 0755 \(shellWord(bootstrapPath))",
            "exec \(shellWord(bootstrapPath))",
        ].joined(separator: "\n")
        lines.append(contentsOf: indented(block, by: 4).components(separatedBy: "\n"))
        return lines.joined(separator: "\n") + "\n"
    }

    /// The bootstrap the guest runs once, unindented.
    ///
    /// Kept whole rather than built from pieces: the marked flavour section is the only part that
    /// differs between `.official` and `.ocd`, and everything around it — the account, the unit,
    /// the env file, the markers — is identical so a fix lands for both flavours at once.
    static func bootstrapScript(settings: GuestServerSettings) -> String {
        let port = clampedPort(settings.port)
        let encodedEnvironment = Data(environmentFile(settings: settings).utf8).base64EncodedString()
        let encodedConfig = settings.configFile.map { Data($0.utf8).base64EncodedString() } ?? ""
        let usernameAssignment = shellWord(
            "Environment=OPENCODE_SERVER_USERNAME=" + systemdValue(settings.username)
        )
        return #"""
        #!/bin/bash
        # OpenCode Local guest bootstrap. cloud-init's runcmd writes this file to
        # /usr/local/sbin/opencode-local-bootstrap on first boot and runs it as root, so a guest
        # that fails to start a server says why on the serial console and in the log.
        #
        # Rerunning it is safe: it keeps /etc/opencode-local/state, skips installing a server whose
        # version already matches the record, and rewrites the secrets file and the unit in place.
        set -euo pipefail

        # cloud-init's runcmd runs with almost no environment: no HOME, a minimal PATH. The server
        # installers expect both — ocd's exits on a missing HOME before it downloads anything, which
        # surfaced as a bare "server-install-failed" and nothing else.
        export HOME=/root
        export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

        readonly ACCOUNT='\#(accountName)'
        readonly READY_MARKER='\#(readyMarker)'
        readonly STEP_MARKER='\#(stepMarker)'
        readonly FAILED_MARKER='\#(failureMarker)'
        readonly CONFIG_MARKER='OPENCODE-LOCAL-CONFIG'
        readonly SERIAL_CONSOLE='\#(serialConsolePath)'
        readonly STATE_DIR='/etc/opencode-local'
        readonly STATE_FILE='\#(stateFilePath)'
        readonly ENV_FILE='\#(environmentFilePath)'
        readonly CONFIG_FILE=\#(shellWord(configPath(account: accountName)))
        readonly CONFIG_FILE_B64='\#(encodedConfig)'
        readonly UNIT_NAME='\#(unitName)'
        readonly UNIT_PATH='/etc/systemd/system/opencode-server.service'
        readonly LOG_FILE='/var/log/opencode-local-bootstrap.log'
        readonly BOOTSTRAP_PATH='/usr/local/sbin/opencode-local-bootstrap'
        readonly BOOTSTRAP_UNIT_NAME='opencode-local-bootstrap.service'
        readonly BOOTSTRAP_UNIT_PATH='/etc/systemd/system/opencode-local-bootstrap.service'
        readonly PORT='\#(port)'

        # The environment file travels as base64 so a password holding a space, a quote, a hash, a
        # dollar sign or a newline can neither end this script's quoting nor the cloud-config block
        # it sits in. The decoded value goes straight into a 0600 file that systemd reads as root:
        # it is never echoed, never logged and never passed as an argument.
        readonly ENV_FILE_B64='\#(encodedEnvironment)'

        \#(flavourSection(settings: settings, port: port))

        say() {
            # The serial console is the app's only view into the guest before it connects, so every
            # step says where it is. Guarded: an image without that console must not fail the run, and
            # then the line goes to stdout, which cloud-init keeps in its own output log. Plain echo:
            # no escape sequences here, because this file is a string inside another file.
            if [ -w "$SERIAL_CONSOLE" ]; then
                echo "$*" > "$SERIAL_CONSOLE" 2>/dev/null || true
            else
                echo "$*" 2>/dev/null || true
            fi
            echo "$*" >> "$LOG_FILE" 2>/dev/null || true
        }

        fail() {
            say "$FAILED_MARKER reason=$1"
            # The reason alone is not something a person can act on, and the console is the only
            # view into the guest the app has: print what the log ends with, then the unit's journal.
            tail -n 30 "$LOG_FILE" 2>/dev/null | while IFS= read -r line; do
                say "  $line"
            done
            journalctl -u "$UNIT_NAME" --no-pager -n 40 >> "$LOG_FILE" 2>/dev/null || true
            exit 1
        }

        decode() {
            printf '%s' "$1" | base64 -d
        }

        write_environment() {
            install -d -m 0700 -o root -g root "$STATE_DIR"
            # 0600 from the first byte: the file holds the server password.
            ( umask 077; decode "$ENV_FILE_B64" > "$ENV_FILE" )
            chown root:root "$ENV_FILE"
            chmod 0600 "$ENV_FILE"
        }

        # The editor's file, written by us rather than by hand inside a VM: the account owns it, and
        # an empty document leaves the image's own config in place.
        write_config() {
            [ -n "$CONFIG_FILE_B64" ] || return 0
            install -d -m 0700 "/home/$ACCOUNT/.config/opencode"
            decode "$CONFIG_FILE_B64" > "$CONFIG_FILE"
            chown -R "$ACCOUNT:$ACCOUNT" "/home/$ACCOUNT/.config" 2>/dev/null || true
            chmod 0600 "$CONFIG_FILE"
        }

        # The console is the only way out of the guest, so the file the editor edits is echoed here
        # on every boot, in one line the app decodes. A document too large for the console is skipped
        # rather than cut: half a JSONC file would be worse than none.
        emit_config() {
            [ -f "$CONFIG_FILE" ] || return 0
            local size
            size=$(wc -c < "$CONFIG_FILE" 2>/dev/null || echo 0)
            if [ "$size" -gt 32768 ]; then
                say "$STEP_MARKER the opencode config is too large to read back"
                return 0
            fi
            say "$CONFIG_MARKER $(base64 -w0 "$CONFIG_FILE" 2>/dev/null || true)"
        }

        wait_for_dns() {
            local host=$1 attempt
            for attempt in {1..60}; do
                if getent hosts "$host" > /dev/null 2>&1; then
                    return 0
                fi
                say "$STEP_MARKER waiting for DNS (attempt $attempt)"
                sleep 2
            done
            return 1
        }

        wait_for_network() {
            local url=$1 attempt
            for attempt in {1..60}; do
                if curl -fsS --max-time 5 -o /dev/null "$url"; then
                    return 0
                fi
                say "$STEP_MARKER waiting for the network (attempt $attempt)"
                sleep 2
            done
            return 1
        }

        # The last line the install itself wrote, so a heartbeat says what it is doing and not only
        # that it is doing something. npm's progress is in the log the whole time.
        log_tail() {
            # No escape sequences here: a stray backslash in this file is a newline by the time bash
            # reads it, which is how this helper first came out broken.
            tail -n 1 "$LOG_FILE" 2>/dev/null | sed 's/[[:cntrl:]]//g' | cut -c1-120
        }

        # Runs one long command in the background and says how long it has been going, every 20
        # seconds, on the serial console. npm on an emulated CPU takes minutes and prints nothing
        # while it does, and a quiet console is indistinguishable from a hung one.
        run_long() {
            local what=$1 command=$2 started pid ticker status
            started=$(date +%s)
            sh -c "$command" >> "$LOG_FILE" 2>&1 &
            pid=$!
            (
                while sleep 20; do
                    local elapsed=$(($(date +%s) - started))
                    say "$STEP_MARKER $what is still running ($((elapsed / 60))m$((elapsed % 60))s): $(log_tail)"
                done
            ) &
            ticker=$!
            status=0
            wait "$pid" || status=$?
            kill "$ticker" 2>/dev/null || true
            wait "$ticker" 2>/dev/null || true
            return "$status"
        }

        # cloud-init's runcmd runs once per boot instance: a first boot whose install failed would
        # never be retried, and the machine would sit there for ever with nothing to start the
        # server. This installs the same script as a boot-time unit that only runs while the install
        # is unfinished — the state file appears when the server is in place — so every boot gets
        # another attempt at it.
        #
        # The unit is written with a heredoc, not printf: a backslash at the end of a line in this
        # file continues it for the shell, and one too many turned the whole unit into commands.
        write_bootstrap_unit() {
            if [ ! -f "$BOOTSTRAP_UNIT_PATH" ]; then
                cat > "$BOOTSTRAP_UNIT_PATH" <<'UNIT'
        [Unit]
        Description=OpenCode Local guest bootstrap, retried until the server is installed
        Wants=network-online.target
        After=network-online.target cloud-final.service
        ConditionPathExists=!/etc/opencode-local/state

        [Service]
        Type=oneshot
        ExecStart=/usr/local/sbin/opencode-local-bootstrap
        RemainAfterExit=yes

        [Install]
        WantedBy=multi-user.target
        UNIT
                chmod 0644 "$BOOTSTRAP_UNIT_PATH"
                systemctl daemon-reload >> "$LOG_FILE" 2>&1 || true
            fi
            systemctl enable "$BOOTSTRAP_UNIT_NAME" >> "$LOG_FILE" 2>&1 || true
        }

        install_base_packages() {
            if command -v apt-get > /dev/null 2>&1; then
                export DEBIAN_FRONTEND=noninteractive
                run_long 'the package index update' 'apt-get update -qq' || return 1
                run_long 'the base package install' 'apt-get install -y curl ca-certificates openssl' || return 1
            elif command -v pacman > /dev/null 2>&1; then
                run_long 'the package install' 'pacman -Sy --noconfirm curl ca-certificates openssl' || return 1
            else
                return 1
            fi
        }

        state_value() {
            [ -f "$STATE_FILE" ] || return 0
            sed -n "s/^$1=//p" "$STATE_FILE" | head -n 1
        }

        write_state() {
            local server=$1 version=$2
            if [ -f "$STATE_FILE" ]; then
                # An existing state survives every rerun; only the recorded install is refreshed.
                sed -i "s|^server=.*|server=$server|; s|^version=.*|version=$version|" "$STATE_FILE"
            else
                printf 'flavour=%s\n' "$FLAVOUR" > "$STATE_FILE"
                printf 'port=%s\n' "$PORT" >> "$STATE_FILE"
                printf 'server=%s\n' "$server" >> "$STATE_FILE"
                printf 'version=%s\n' "$version" >> "$STATE_FILE"
            fi
            chmod 0600 "$STATE_FILE"
        }

        server_version() {
            "$1" --version 2>/dev/null | head -n 1 || true
        }

        write_unit() {
            local server_bin=$1
            {
                printf '%s\n' \
                    '[Unit]' \
                    'Description=opencode server for OpenCode Mobile' \
                    'Wants=network-online.target' \
                    'After=network-online.target' \
                    '' \
                    '[Service]' \
                    'Type=simple' \
                    "User=$ACCOUNT" \
                    "Group=$ACCOUNT" \
                    "WorkingDirectory=/home/$ACCOUNT" \
                    'EnvironmentFile=\#(environmentFilePath)' \
                    \#(usernameAssignment) \
                    "ExecStart=\"$server_bin\" $SERVE_ARGS" \
                    'Restart=on-failure' \
                    'RestartSec=2s' \
                    '' \
                    '[Install]' \
                    'WantedBy=multi-user.target'
            } > "$UNIT_PATH"
            chmod 0644 "$UNIT_PATH"
        }

        wait_for_server() {
            local attempt
            for attempt in {1..150}; do
                if systemctl is-active --quiet "$UNIT_NAME" \
                    && curl -sS -o /dev/null --max-time 2 "http://127.0.0.1:$PORT/"; then
                    return 0
                fi
                sleep 2
            done
            return 1
        }

        main() {
            # First, before anything can fail: a run that says nothing is indistinguishable from a run
            # that never happened, and those two need different answers from the app.
            say "$STEP_MARKER the guest's install script started"

            # An unexpected exit says so: `set -e` leaves through the trap, and a silent death was the
            # one failure mode the console could not show.
            trap 'code=$?; if [ "$code" -ne 0 ]; then say "$STEP_MARKER the install script exited with code $code"; fi' EXIT

            # The state directory exists before anything writes to it: the install's result is
            # recorded right after it finishes, and a redirect into a missing directory fails the
            # script with "No such file or directory" instead.
            install -d -m 0700 -o root -g root "$STATE_DIR"

            # One run at a time: cloud-init's runcmd and the boot unit can both start on a boot.
            # Guarded, because a missing flock must not end the run without saying why.
            if command -v flock > /dev/null 2>&1; then
                exec 9> /run/opencode-local-bootstrap.lock
                if ! flock -n 9; then
                    exit 0
                fi
            fi

            write_bootstrap_unit
            say "$STEP_MARKER starting the server install"

            local probe
            if command -v apt-get > /dev/null 2>&1; then
                probe='deb.debian.org'
            elif command -v pacman > /dev/null 2>&1; then
                probe='archlinux.org'
            else
                fail 'unsupported-distribution'
            fi

            say "$STEP_MARKER waiting for DNS to resolve $probe"
            wait_for_dns "$probe" || fail 'dns-unavailable'

            say "$STEP_MARKER installing the base packages"
            install_base_packages || fail 'base-packages-failed'

            say "$STEP_MARKER waiting for the network"
            wait_for_network "https://$probe/" || fail 'network-unavailable'

            local server_bin recorded_server recorded_version current_version
            server_bin=''
            current_version=''
            recorded_server=$(state_value server)
            recorded_version=$(state_value version)
            if [ -n "$recorded_server" ] && [ -x "$recorded_server" ]; then
                server_bin=$recorded_server
                current_version=$(server_version "$server_bin")
            fi

            if [ -n "$server_bin" ] && [ -n "$recorded_version" ] \
                && [ "$current_version" = "$recorded_version" ]; then
                say "$STEP_MARKER the server is already installed"
            else
                say "$STEP_MARKER installing the server"
                install_server || fail 'server-install-failed'
                server_bin=$(server_binary || true)
                if [ -z "$server_bin" ] || [ ! -x "$server_bin" ]; then
                    fail 'server-not-installed'
                fi
                current_version=$(server_version "$server_bin")
                write_state "$server_bin" "$current_version"
            fi

            say "$STEP_MARKER writing the server environment"
            write_environment || fail 'environment-failed'

            if [ -n "$CONFIG_FILE_B64" ]; then
                say "$STEP_MARKER writing the opencode config"
                write_config || fail 'config-failed'
            fi
            emit_config || true

            install -d -m 0755 "/home/$ACCOUNT"
            chown "$ACCOUNT:$ACCOUNT" "/home/$ACCOUNT" 2>/dev/null || true

            say "$STEP_MARKER writing the server unit"
            write_unit "$server_bin" || fail 'unit-failed'

            systemctl daemon-reload >> "$LOG_FILE" 2>&1 || fail 'systemd-reload-failed'
            systemctl enable "$UNIT_NAME" >> "$LOG_FILE" 2>&1 || fail 'systemd-enable-failed'
            systemctl restart "$UNIT_NAME" >> "$LOG_FILE" 2>&1 || fail 'systemd-start-failed'

            say "$STEP_MARKER waiting for the server"
            if ! wait_for_server; then
                journalctl -u "$UNIT_NAME" --no-pager -n 60 >> "$LOG_FILE" 2>/dev/null || true
                fail 'server-not-ready'
            fi

            say "$READY_MARKER flavour=$FLAVOUR port=$PORT path=$server_bin"
        }

        main "$@"
        """#
    }

    /// The root-only systemd environment file the unit reads. Every value carries systemd's own
    /// quoting, so a password with spaces, `#`, `$`, a quote or a newline survives the parser.
    static func environmentFile(settings: GuestServerSettings) -> String {
        "OPENCODE_SERVER_USERNAME=\(systemdValue(settings.username))\n"
            + "OPENCODE_SERVER_PASSWORD=\(systemdValue(settings.password))\n"
    }

    /// The part of the bootstrap that depends on the flavour, bracketed by marker comments.
    ///
    /// `flavourSection` is the only difference between the two documents, which is why the serve
    /// command line, the install step and the flavour name live here and nowhere else.
    private static func flavourSection(settings: GuestServerSettings, port: Int) -> String {
        switch settings.flavour {
        case .official:
            return #"""
            # --- flavour: official ---
            readonly FLAVOUR='official'
            # The serve command line for this flavour, and the only place in the guest that names it.
            readonly SERVE_ARGS='serve --hostname 0.0.0.0 --port \#(port)'
            readonly OCD_SOURCE_B64=''

            install_server() {
                say "$STEP_MARKER installing nodejs and npm"
                if command -v apt-get > /dev/null 2>&1; then
                    run_long 'the nodejs install' 'apt-get install -y nodejs npm' || return 1
                elif command -v pacman > /dev/null 2>&1; then
                    run_long 'the nodejs install' 'pacman -S --noconfirm nodejs npm' || return 1
                else
                    return 1
                fi
                # The long one: hundreds of packages to fetch and unpack on one or two emulated
                # cores. It reports its elapsed time on the console every 20 seconds.
                say "$STEP_MARKER installing opencode with npm, the slow step"
                run_long 'the npm install' 'npm install -g opencode-ai@latest' || return 1
            }

            server_binary() {
                command -v opencode
            }
            # --- end flavour ---
            """#
        case .ocd:
            let source = Data((settings.ocdSource ?? "").utf8).base64EncodedString()
            return #"""
            # --- flavour: ocd ---
            readonly FLAVOUR='ocd'
            # This serve command line is provisional. ocd's CLI declares `serve --hostname`; the
            # draft settings note had `--host`, which ocd rejects as an unknown option, so this uses
            # the flag the binary accepts. It lives here alone so a renamed flag costs a new seed,
            # not a guest reinstall.
            readonly SERVE_ARGS='serve --hostname 0.0.0.0 --port \#(port)'
            # A URL or a build command from the app; empty means the published release below.
            readonly OCD_SOURCE_B64='\#(source)'

            install_server() {
                local source
                source=$(decode "$OCD_SOURCE_B64")
                case "$source" in
                    http://*|https://*)
                        say "$STEP_MARKER downloading ocd"
                        run_long 'the ocd download' "curl -fL --retry 3 --max-time 600 -o /usr/local/bin/ocd '$source'" || return 1
                        chmod 0755 /usr/local/bin/ocd
                        ;;
                    '')
                        # The published release for this platform, installed system wide. The
                        # installer's own path edits and service restart are for interactive users
                        # and would fight this unit.
                        say "$STEP_MARKER downloading the ocd release"
                        run_long 'the ocd install' 'curl -fsSL --retry 3 --max-time 600 https://raw.githubusercontent.com/sphinxid/ocd/main/scripts/install.sh | OCD_INSTALL_DIR=/usr/local/bin OCD_NO_MODIFY_PATH=1 OCD_NO_RESTART=1 bash -s -- --no-modify-path --no-restart' || return 1
                        ;;
                    *)
                        # Anything else is a build command the app chose; it runs in a scratch
                        # directory and must leave an `ocd` on PATH. This can take tens of minutes,
                        # so it reports its elapsed time as it goes.
                        say "$STEP_MARKER building ocd, which can take a long while"
                        run_long 'the ocd build' "cd /tmp && bash -c '$source'" || return 1
                        ;;
                esac
            }

            server_binary() {
                command -v ocd
            }
            # --- end flavour ---
            """#
        }
    }

    // MARK: - Escaping

    /// A YAML double-quoted scalar. The quote, the backslash and every character YAML treats as a
    /// break are escaped, so a value can neither end the scalar nor start a new YAML node. The
    /// Unicode line separators count as breaks here even though they are printable.
    static func yamlString(_ value: String) -> String {
        var escaped = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += #"\\"#
            case "\"": escaped += #"\""#
            case "\n": escaped += #"\n"#
            case "\r": escaped += #"\r"#
            case "\t": escaped += #"\t"#
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    escaped += String(format: "\\x%02X", scalar.value)
                } else if scalar.value == 0x2028 || scalar.value == 0x2029 {
                    escaped += String(format: "\\u%04X", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped + "\""
    }

    /// A value for a systemd environment assignment: double-quoted with the C escapes systemd
    /// unquotes. `Environment=` and `EnvironmentFile=` share that syntax, so this one escaper
    /// covers both the unit file and the env file.
    static func systemdValue(_ value: String) -> String {
        var escaped = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\\": escaped += #"\\"#
            case "\"": escaped += #"\""#
            case "\n": escaped += #"\n"#
            case "\r": escaped += #"\r"#
            case "\t": escaped += #"\t"#
            default:
                if scalar.value < 0x20 || scalar.value == 0x7F {
                    escaped += String(format: "\\x%02X", scalar.value)
                } else {
                    escaped.unicodeScalars.append(scalar)
                }
            }
        }
        return escaped + "\""
    }

    /// A single-quoted shell word: everything inside is literal, and a quote becomes `'\''`.
    static func shellWord(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }

    /// A port inside the range a TCP socket accepts. A port outside it cannot work, so the document
    /// gets the nearest usable one instead of a command systemd would reject.
    static func clampedPort(_ port: Int) -> Int {
        min(max(port, 1), 65_535)
    }

    /// `text` with each non-empty line indented, so it can sit inside a YAML literal block.
    static func indented(_ text: String, by spaces: Int) -> String {
        let prefix = String(repeating: " ", count: spaces)
        return text
            .components(separatedBy: "\n")
            .map { $0.isEmpty ? "" : prefix + $0 }
            .joined(separator: "\n")
    }
}
