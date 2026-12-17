# Source-of-truth nix-darwin configuration for this Mac -- the "config meat".
#
# Consumed by the thin root-owned anchor at /etc/nix-darwin/flake.nix as a
# rev-pinned git+file input. This flake is deliberately INPUT-FREE: every input
# -- and every rev pin, each of which is a trust decision -- is declared by the
# root-owned anchor and synced from the root-owned /var/db/pinned slots by
# `pinnix deploy`. A user-writable repo must never get to choose its own pins,
# so it names none; the anchor passes its own resolved inputs to mkOutputs.
{
  outputs = { self }: {
    lib.mkOutputs = inputs:
      let
        # darwin-rebuild (and pinnix deploy, which invokes it attr-less)
        # resolves darwinConfigurations.$(scutil --get LocalHostName). Nothing
        # was holding that name steady: macOS rewrites LocalHostName on LAN
        # name collisions, and a rewrite silently breaks every attr-less
        # rebuild. Declaring it makes activation converge live state back to
        # this attr instead. The attr and the declaration must stay equal, so
        # both come from this one binding -- they cannot drift apart in source.
        #
        # The value is the live LocalHostName, verified UNSANDBOXED: under the
        # Seatbelt sandbox `scutil --get LocalHostName` cannot reach configd
        # and silently returns "MacBook-Pro", derived from ComputerName, with
        # no error. mDNS agrees with the real value (tildes-macbook-pro.local).
        localHostName = "Tildes-MacBook-Pro";
      in {
      darwinConfigurations.${localHostName} = inputs.nix-darwin.lib.darwinSystem {
        system = "aarch64-darwin";  # change if Intel
        modules = [
          ./modules/lix.nix
          ./modules/sudowhat.nix
          ./modules/environment.nix
          ./modules/git.nix
          ./modules/xdg.nix
          ./modules/fish.nix
          ./modules/pinned.nix
          ./modules/pinnix.nix
          ./modules/locked.nix
          ./modules/sudo.nix
          ./modules/one-password.nix
          ./modules/ghostty.nix
          ./modules/weechat.nix
          ./modules/container.nix
          ./modules/localhosts.nix
          ./modules/command-restore.nix
          inputs.sudowhat.darwinModules.default
          inputs.claude-hardening.darwinModules.claude
          inputs.claude-hardening.darwinModules.git-trust
          inputs.claude-hardening.darwinModules.direnv-trust
          inputs.pinned.darwinModules.default
          inputs.pinnix.darwinModules.default
          inputs.locked.darwinModules.default
          inputs.localhosts.darwinModules.default
          ({ config, ... }: {
            claude.user = "jooize";
            # The pin lives beside the ROOT-OWNED anchor, not in this repo:
            # `inputs.self` is /etc/nix-darwin (the flake actually being
            # evaluated), so pure eval can read it and nothing running as the
            # user can write it. Written only by `sudo claude-update-pin` via
            # `claude-update`, which re-validates shape and refuses
            # downgrades; a version bump is therefore NOT a commit here.
            claude.pinFile = "${inputs.self}/claude/claude-pin.json";
            # The container image and vm guest get the SAME derivation this
            # system installs -- byte-identical to what the sudoers
            # Digest_Spec commits to (pinned's readOnly package option).
            claude.pinnedPackage = config.security.pinned.package;
            # Deploy advice claude-update prints after staging a pin
            # (advisory only, never executed). Declared here rather than
            # detected at runtime: this flake is the composition point that
            # KNOWS pinnix is the deploy path, and a root-bound suggestion
            # must not be steered by ambient PATH/config state.
            claude.rebuildCommand = "pinnix deploy";
            # git trust: the shim lands in this user's per-user profile, first on
            # PATH; the hook dispatcher bakes pinned by store path, like the shim.
            gitTrust.user = "jooize";
            gitTrust.pinnedPackage = config.security.pinned.package;
            # direnv trust: the gate the fish and zsh inits install runs
            # `pinned verify` on the nearest .envrc, by the same store path.
            direnvTrust.pinnedPackage = config.security.pinned.package;
            # Tab restore: a noted `claude` line resumes the tab's own
            # session. claude-hardening installs claude-continue in this
            # user's root-owned profile; this path survives updates.
            commandRestore.resumeHelpers.claude = "/etc/profiles/per-user/jooize/bin/claude-continue";
          })
          ({ pkgs, lib, ... }: {
            system.stateVersion = 5;
            nixpkgs.hostPlatform = "aarch64-darwin";
            # vm lane (claude-vm) needs tart and softnet (both unfree
            # FSL-1.1-ALv2; softnet since 0.20.0) + packer (unfree BUSL).
            # 1password-cli is the op binary (1Password EULA;
            # modules/one-password.nix). Admit ONLY these by name -
            # everything else stays gated.
            nixpkgs.config.allowUnfreePredicate = pkg:
              builtins.elem (lib.getName pkg) [ "tart" "softnet" "packer" "1password-cli" ];
          })
          {
            # Declared identity. networking.hostName is deliberately left unset:
            # the DHCP/DNS-derived hostname stays unmanaged.
            networking.localHostName = localHostName;
            networking.computerName = "MacBook Pro";
            # nix-darwin runs all activation as root and requires the target
            # user for per-user surfaces (launchd.user.envVariables in xdg.nix,
            # which already binds $HOME to this user) to be named explicitly.
            system.primaryUser = "jooize";
          }
        ];
      };
      apps = inputs.claude-hardening.apps;
    };
  };
}
