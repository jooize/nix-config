{ lib, pkgs, ... }:
let
  # Apple's `container` CLI, from Apple's own signed installer. nixpkgs lags
  # (the system pin had 0.12.3 and nixpkgs-unstable 1.5.0 when Apple
  # released 1.6.1), so this module owns the recipe instead of overriding
  # nixpkgs': nixpkgs-unstable now builds from source and re-signs ad hoc,
  # which would break a src override on the next nixpkgs update.
  #
  # To move to a new release, check Apple's signature and notarization
  # outside the Claude sandbox (inside it, every signature reads invalid),
  # then pin the version and the hash nix prints:
  #
  #   nix store prefetch-file \
  #     https://github.com/apple/container/releases/download/VERSION/container-VERSION-installer-signed.pkg
  #   pkgutil --check-signature /nix/store/...-container-VERSION-installer-signed.pkg
  #
  # Expect "Developer ID Installer: Apple Inc. - Containerization
  # (UPBK2H6LZM)" and "trusted by the Apple notary service".
  release = {
    version = "1.6.1";
    hash = "sha256-zUeEaBnwZHjQZwYO/iHlFrVirAqa+O7K1tX+oLVWsgA=";
  };

  container = pkgs.stdenvNoCC.mkDerivation (finalAttrs: {
    pname = "container";
    inherit (release) version;

    src = pkgs.fetchurl {
      url = "https://github.com/apple/container/releases/download/${finalAttrs.version}/container-${finalAttrs.version}-installer-signed.pkg";
      inherit (release) hash;
    };

    nativeBuildInputs = [
      pkgs.libarchive
      pkgs.xar
      pkgs.installShellFiles
      pkgs.makeBinaryWrapper
    ];

    dontUnpack = true;
    # The binaries keep Apple's signatures; stripping or patching them
    # would invalidate those signatures and their entitlements.
    dontStrip = true;
    dontPatchShebangs = true;

    installPhase = ''
      runHook preInstall
      mkdir -p $out
      xar -xf $src Payload
      bsdtar --extract --file Payload --directory $out
      # Apple's scripts that update or remove an install under /usr/local.
      # Here updates come from this module, and the store is read-only.
      rm $out/bin/update-container.sh $out/bin/uninstall-container.sh
      runHook postInstall
    '';

    # `container` finds its plugins and its API server under its install
    # root: CONTAINER_INSTALL_ROOT, else the parent of the folder it was
    # started from, without resolving symlinks (Sources/ContainerPlugin/
    # InstallRoot.swift in 1.6.1). Started as
    # /run/current-system/sw/bin/container, that would be
    # /run/current-system/sw, which has no libexec/container. The wrappers
    # set the package itself as the default, as nixpkgs' own recipe does;
    # Apple's signed binaries stay unchanged beside them.
    postFixup = ''
      wrapProgram $out/bin/container --set-default CONTAINER_INSTALL_ROOT $out
      wrapProgram $out/bin/container-apiserver --set-default CONTAINER_INSTALL_ROOT $out
    '';

    postInstall = ''
      installShellCompletion --cmd container \
        --bash <($out/bin/container --generate-completion-script bash) \
        --fish <($out/bin/container --generate-completion-script fish) \
        --zsh <($out/bin/container --generate-completion-script zsh)
    '';

    nativeInstallCheckInputs = [ pkgs.versionCheckHook ];
    doInstallCheck = true;

    meta = {
      description = "Create and run Linux containers using lightweight virtual machines on a Mac";
      homepage = "https://github.com/apple/container";
      license = lib.licenses.asl20;
      mainProgram = "container";
      platforms = [ "aarch64-darwin" ];
      sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    };
  });
in
{
  # A SYSTEM package -> /run/current-system/sw/bin, root-owned. The
  # local-serving skill runs `container` from PATH. Its services start with
  # `container system start`, which registers them at the current store
  # path.
  environment.systemPackages = [ container ];
}
