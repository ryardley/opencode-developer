{
  description = "ralph: work through tk tickets with a sandboxed opencode";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    agent-sandbox.url = "github:archie-judd/agent-sandbox.nix";
    llm-agents.url = "github:numtide/llm-agents.nix";
  };

  outputs =
    {
      self,
      nixpkgs,
      agent-sandbox,
      llm-agents,
      ...
    }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];
      forAllSystems = nixpkgs.lib.genAttrs systems;

      # Domain allowlist for the sandbox's filtering proxy, read from
      # allow-hosts.txt (one host per line, '#' comments). Matched by suffix,
      # so "crates.io" also allows static.crates.io.
      baseAllowedDomains = let
        lib = nixpkgs.lib;
        lines = lib.splitString "\n" (builtins.readFile ./allow-hosts.txt);
        entries = builtins.filter (l: l != "" && !(lib.hasPrefix "#" l)) (map lib.trim lines);
      in builtins.listToAttrs (map (d: {
        name = d;
        value = "*";
      }) entries);
    in
    {
      lib = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          sbx = agent-sandbox.lib.${system};

          # tk-tickets (github.com/wedow/ticket), pinned to the same rev the
          # pool-watcher devenv uses.
          ticketSrc = pkgs.fetchFromGitHub {
            owner = "wedow";
            repo = "ticket";
            rev = "194b71a8bbc3771da1ce9f579395937c976bbddc";
            hash = "sha256-S7nA8IiOCYqA6ic1b5MkE7fUCtViUiEUVeJ4HV1re2o=";
          };
          tk = pkgs.writeShellApplication {
            name = "tk";
            runtimeInputs = with pkgs; [
              coreutils
              gnused
              gawk
              gnugrep
              ripgrep
              jq
              git
            ];
            text = ''
              exec ${pkgs.bash}/bin/bash ${ticketSrc}/ticket "$@"
            '';
          };

          # tkt (github.com/lawrips/tkt), a TUI for inspecting tickets.
          tkt = pkgs.buildGoModule {
            pname = "tkt";
            version = "unstable-2026-11-21";

            src = pkgs.fetchFromGitHub {
              owner = "lawrips";
              repo = "tkt";
              rev = "87795652ce0ca2f4bf07115504ae825c12b82e94";
              hash = "sha256-iGtBYujnhY+xmzDeh5Uu4dcwdjYrEhBy77J6UbYrGHU=";
            };

            vendorHash = "sha256-ESMJUW7egfyEdV2WgQtxgkX45KbB6ytww+ft3rxEUms=";

            subPackages = [ "cmd/tkt" ];

            doCheck = false;
            meta.mainProgram = "tkt";
          };

          # The tk-tickets opencode skill (SKILL.md) bundled with the flake.
          # ralph installs it into each target repo's `.opencode/skills/` so
          # both sandboxed and interactive opencode discover it.
          tkTicketsSkill = pkgs.writeTextFile {
            name = "tk-tickets-skill";
            text = builtins.readFile ./skills/tk-tickets/SKILL.md;
          };

          # The podman opencode skill (SKILL.md) bundled with the flake. ralph
          # installs it alongside tk-tickets so the agent knows how to run a
          # compose stack through the container sidecar.
          podmanSkill = pkgs.writeTextFile {
            name = "podman-skill";
            text = builtins.readFile ./skills/podman/SKILL.md;
          };

          # opencode v1 (matches the version ralph was built against; the host
          # runs 1.18.29 and uses the v1 config format). Switch to the v2 CLI
          # by using `pkg = pkgs.opencode;` instead.
          mkOpencode = {
            extraAllowedDomains ? [ ],
            extraEnv ? { },
            containerSidecar ? null,
          }:
            let
              sandboxPackages = sbx.commonTools
                ++ (with pkgs; [
                  cargo
                  rustc
                  nodejs_22
                  yarn
                  foundry
                ])
                ++ pkgs.lib.optionals (containerSidecar != null) (with pkgs; [
                  podman
                  podman-compose
                ]);
              # The sandbox's fixed toolchain. The active devenv profile is
              # prepended at launch, so whatever the target repo's devenv
              # installs wins over these.
              sandboxPath = pkgs.lib.makeBinPath (sandboxPackages ++ [ pkgs.bashInteractive ]);
              sidecarPort =
                if containerSidecar != null then (containerSidecar.port or 2375) else null;
              sandboxed = sbx.mkSandbox {
                pkg = llm-agents.packages.${system}.opencode;
                binName = "opencode";
                outName = "opencode";
                allowedPackages = sandboxPackages;
                # When the host auth file is a symlink, the wrapper copies it
                # into a temp data dir and points XDG_DATA_HOME at it (the
                # launcher refuses symlinks to non-nix-store paths). When it is
                # a real file, the wrapper binds it directly and leaves
                # XDG_DATA_HOME at the sandbox's ephemeral home. The temp dir is
                # bound read-write so opencode can write its state, and removed
                # when the wrapper exits.
                rwDirs = [ "$SANDBOX_DATA_DIR" ];
                # The whole store is bound read-only so the devenv profile's
                # binaries and their libraries resolve. This exposes every
                # package in the store, not just the ones on PATH.
                roDirs = [ "$HOME/.config/opencode" "/nix/store" ];
                roFiles = [ "$SANDBOX_AUTH_FILE" ];
                # The container sidecar's API is a host-local TCP service. Only
                # allow its port when the caller opted in, so a host without the
                # sidecar does not get a broken podman or an open port.
                allowedHostPorts = pkgs.lib.optional (containerSidecar != null) sidecarPort;
                env = {
                  # opencode's CLI talks to its local background service over
                  # loopback; it must bypass the filtering proxy.
                  NO_PROXY = "localhost,127.0.0.1,::1";
                  OPENCODE_ENABLE_EXA = "1";
                  OPENCODE_WEBSEARCH_PROVIDER = "exa";
                  # The wrapper sets this to a temp dir holding a copy of the
                  # host auth file when it is a symlink, or to the default data
                  # dir when it is a real file.
                  XDG_DATA_HOME = "$SANDBOX_XDG_DATA_HOME";
                  # Prepend the active devenv profile (set by `devenv shell`) so
                  # the repo's tools are on PATH, then the sandbox's fixed
                  # toolchain. The profile is empty when not launched from a
                  # devenv shell.
                  PATH = "\${DEVENV_PROFILE:+$DEVENV_PROFILE/bin:}${sandboxPath}";
                  # The sandbox masks $HOME, so git cannot read the host's global
                  # gitconfig and `git commit` would fail with no declared
                  # identity. Resolve the identity from the host's git config at
                  # launch and pass it in as env vars. The values are shell
                  # expressions expanded on the host before the sandbox starts.
                  # Override by passing extraEnv or setting user.name/user.email.
                  GIT_AUTHOR_NAME = "\"$(git config user.name)\"";
                  GIT_AUTHOR_EMAIL = "\"$(git config user.email)\"";
                  GIT_COMMITTER_NAME = "\"$(git config user.name)\"";
                  GIT_COMMITTER_EMAIL = "\"$(git config user.email)\"";
                } // pkgs.lib.optionalAttrs (containerSidecar != null) {
                  # The sandbox reaches the sidecar's API through allowedHostPorts
                  # above; loopback is in NO_PROXY, so the connection bypasses the
                  # filtering proxy.
                  CONTAINER_HOST = "tcp://127.0.0.1:${toString sidecarPort}";
                } // extraEnv;
                allowedDomains = baseAllowedDomains
                  // builtins.listToAttrs (map (d: {
                    name = d;
                    value = "*";
                  }) extraAllowedDomains);
              };
              # The launcher refuses symlinks to non-nix-store paths, so when
              # the host auth file is a symlink the wrapper copies its target
              # into a temp data dir and points XDG_DATA_HOME at it. A real file
              # is bound directly and opencode keeps its default data dir. The
              # temp dir is removed when the wrapper exits.
              wrapper = pkgs.writeShellScript "opencode-wrapper" ''
                set -uo pipefail
                host_data_home="''${XDG_DATA_HOME:-$HOME/.local/share}"
                auth_link="$host_data_home/opencode/auth.json"
                data_dir=$(${pkgs.coreutils}/bin/mktemp -d) || exit 1
                trap '${pkgs.coreutils}/bin/rm -rf "$data_dir"' EXIT
                if [ -L "$auth_link" ]; then
                  ${pkgs.coreutils}/bin/mkdir -p "$data_dir/opencode"
                  ${pkgs.coreutils}/bin/cp "$(${pkgs.coreutils}/bin/readlink -f "$auth_link")" "$data_dir/opencode/auth.json"
                  ${pkgs.coreutils}/bin/chmod 600 "$data_dir/opencode/auth.json"
                  export SANDBOX_AUTH_FILE="$data_dir/opencode/auth.json"
                  export SANDBOX_XDG_DATA_HOME="$data_dir"
                else
                  export SANDBOX_AUTH_FILE="$auth_link"
                  export SANDBOX_XDG_DATA_HOME="$host_data_home"
                fi
                export SANDBOX_DATA_DIR="$data_dir"
                ${sandboxed}/bin/opencode "$@"
              '';
            in
            pkgs.runCommand "opencode" { } ''
              mkdir -p $out/bin
              install -m 0755 ${wrapper} $out/bin/opencode
            '';

          mkRalph = opencode: pkgs.runCommand "ralph" {
            nativeBuildInputs = with pkgs; [ makeWrapper ];
          } ''
            mkdir -p "$out/bin" "$out/share/tk-tickets" "$out/share/podman"
            install -m 0755 ${./ralph.sh} "$out/bin/ralph"
            install -m 0644 ${tkTicketsSkill} "$out/share/tk-tickets/SKILL.md"
            install -m 0644 ${podmanSkill} "$out/share/podman/SKILL.md"
            wrapProgram "$out/bin/ralph" \
              --prefix PATH : "${pkgs.lib.makeBinPath (with pkgs; [
                coreutils
                gnused
                gawk
                gnugrep
                git
                tk
                opencode
              ])}"
          '';

          # archive: delete closed tk tickets (git rm + commit). No opencode
          # needed, so it is a plain wrapper around archive.sh.
          mkArchive = pkgs.runCommand "archive" {
            nativeBuildInputs = with pkgs; [ makeWrapper ];
          } ''
            mkdir -p "$out/bin"
            install -m 0755 ${./archive.sh} "$out/bin/archive"
            wrapProgram "$out/bin/archive" \
              --prefix PATH : "${pkgs.lib.makeBinPath (with pkgs; [
                coreutils
                gnused
                gawk
                gnugrep
                git
              ])}"
          '';

          # install-skills: install the bundled opencode skills into a repo or
          # the host config without running ralph.
          mkInstallSkills = pkgs.runCommand "install-skills" {
            nativeBuildInputs = with pkgs; [ makeWrapper ];
          } ''
            mkdir -p "$out/bin" "$out/share/tk-tickets" "$out/share/podman"
            install -m 0755 ${./install-skills.sh} "$out/bin/install-skills"
            install -m 0644 ${tkTicketsSkill} "$out/share/tk-tickets/SKILL.md"
            install -m 0644 ${podmanSkill} "$out/share/podman/SKILL.md"
            wrapProgram "$out/bin/install-skills" \
              --prefix PATH : "${pkgs.lib.makeBinPath (with pkgs; [
                coreutils
                gnused
                gawk
                gnugrep
                git
              ])}"
          '';

          # kill-ralph: stop a running ralph loop and its opencode children.
          # procps (pgrep/ps) is Linux-only; on darwin the system tools are
          # used from the inherited PATH.
          mkKillRalph = pkgs.runCommand "kill-ralph" {
            nativeBuildInputs = with pkgs; [ makeWrapper ];
          } ''
            mkdir -p "$out/bin"
            install -m 0755 ${./kill-ralph.sh} "$out/bin/kill-ralph"
            wrapProgram "$out/bin/kill-ralph" \
              --prefix PATH : "${pkgs.lib.makeBinPath (
                with pkgs; [ coreutils ] ++ lib.optional stdenv.isLinux procps
              )}"
          '';
        in
        {
          inherit tk tkt tkTicketsSkill podmanSkill mkOpencode mkRalph mkArchive mkInstallSkills mkKillRalph;
        }
      );
      packages = forAllSystems (
        system:
        let
          lib = self.lib.${system};
          opencode = lib.mkOpencode { };
          ralph = lib.mkRalph opencode;
          archive = lib.mkArchive;
          install-skills = lib.mkInstallSkills;
          kill-ralph = lib.mkKillRalph;
        in
        {
          inherit (lib) tk tkt;
          tk-tickets-skill = lib.tkTicketsSkill;
          podman-skill = lib.podmanSkill;
          inherit opencode ralph archive install-skills kill-ralph;
          # Raw (unsandboxed) opencode, for debugging.
          opencode-raw = llm-agents.packages.${system}.opencode;
          default = ralph;
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            packages = [
              self.packages.${system}.ralph
              self.packages.${system}.archive
              self.packages.${system}.install-skills
              self.packages.${system}.kill-ralph
              self.packages.${system}.tk
              self.packages.${system}.tkt
              self.packages.${system}.opencode
            ];
            shellHook = ''
              echo "ralph: tk-ticket driver with a sandboxed opencode (v1 via llm-agents.nix)."
              echo "  cd <repo-with-.tickets> && ralph --dry-run"
              echo "  archive: delete closed tk tickets"
              echo "  install-skills: install the bundled opencode skills without ralph"
              echo "  kill-ralph: stop a running ralph loop"
              echo "  ralph, archive, install-skills, kill-ralph, tk, opencode are on PATH."
            '';
          };
        }
      );

      nixosModules.containerSidecar = import ./nix/container-sidecar.nix;
    };
}
