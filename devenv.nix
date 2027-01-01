{
  inputs,
  lib,
  pkgs,
  ...
}:

{
  # Prevent devenv 2.4 `devenv shell` from pulling `devenv:enterTest` (and `devenv:git-hooks:run`) on shell entry.
  tasks."devenv:enterTest".after = lib.mkForce [ ];

  packages = [
    pkgs.git
    pkgs.nushell
    pkgs.trufflehog
    pkgs.kubectl
    pkgs.kubernetes-helm
    pkgs.kustomize
    pkgs.kubeconform
    pkgs.kubernetes-validate
    pkgs.yamllint
    pkgs.yq-go
    pkgs.nixfmt
    pkgs.kind
    pkgs.k9s
  ];

  dotenv.enable = true;

  git-hooks.hooks = {
    # core hygiene — нулевая стоимость, максимальная польза
    check-added-large-files.enable = true;
    check-merge-conflicts.enable = true;
    end-of-file-fixer.enable = true;
    trim-trailing-whitespace.enable = true;
    detect-private-keys = {
      enable = true;
      excludes = [ "^k8s/charts/" ];
    };

    # Secret guardrails (plaintext kind: Secret & unencrypted SOPS annotations)
    secret-guardrails = {
      enable = true;
      name = "Secret guardrails";
      entry = "scripts/check-secret-guardrails.sh";
      files = "\\.ya?ml$";
      excludes = [
        "^k8s/.*/templates/"
        "^k8s/charts/"
      ];
      pass_filenames = true;
    };

    # format validation — по наличию файлов
    check-json.enable = true;

    # Nix
    nixfmt.enable = true;

    # YAML
    yamllint = {
      enable = true;
      excludes = [
        "^k8s/.*/templates/"
        "^k8s/charts/"
      ];
      settings = {
        strict = true;
        configuration = ''
          extends: default

          rules:
            comments-indentation: disable
            document-start: disable
            indentation: disable
            line-length: disable
            truthy: disable
        '';
      };
    };

    # Kubernetes/Helm/Kustomize/Flux
    kubernetes-manifests = {
      enable = true;
      name = "Kubernetes manifests";
      entry = "validate-kubernetes";
      files = "^k8s/.*\\.ya?ml$";
      excludes = [
        "^k8s/.*/templates/"
        "^k8s/charts/"
      ];
      pass_filenames = true;
    };

    helm-charts = {
      enable = true;
      name = "Helm charts";
      entry = "validate-helm";
      files = "^k8s/.*/(Chart\\.yaml|Chart\\.lock|values.*\\.yaml|values\\.schema\\.json|templates/.*)$";
      pass_filenames = false;
    };

    # heavy — pre-push только
    trufflehog = {
      enable = true;
      name = "TruffleHog";
      entry = "trufflehog git file://. --since-commit HEAD~1 --fail";
      pass_filenames = false;
      stages = [ "pre-push" ];
    };
  };
  scripts = {

    scan-secrets.exec = ''
      set -euo pipefail
      cd "$DEVENV_ROOT"

      exec trufflehog multi-scan \
        --config "$DEVENV_ROOT/.trufflehog.yaml" \
        --results=verified,unknown,unverified \
        --fail
    '';

    validate-rendered.exec = ''
      set -euo pipefail

      tmp="$(mktemp --suffix=.yaml)"
      trap 'rm -f "$tmp"' EXIT

      if (( $# > 0 )); then
        cat "$@" > "$tmp"
      else
        cat > "$tmp"
      fi

      kubernetes-validate --strict --quiet "$tmp"

      kubeconform \
        -strict \
        -summary \
        -ignore-missing-schemas \
        -schema-location '${inputs.crd-schemas}/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json' \
        "$tmp"
    '';

    validate-kubernetes.exec = ''
      set -euo pipefail
      cd "$DEVENV_ROOT"

      tmp="$(mktemp)"
      trap 'rm -f "$tmp"' EXIT

      if (( $# > 0 )); then
        files=("$@")
      else
        mapfile -d "" -t files < <(
          find k8s -type f \( -name '*.yaml' -o -name '*.yml' \) \
            ! -path '*/templates/*' -print0 | sort -z
        )
      fi

      resources=0
      for file in "''${files[@]}"; do
        [[ -f "$file" ]] || continue
        [[ "$file" == */templates/* ]] && continue

        rendered="$(yq eval-all \
          'select(tag == "!!map" and has("apiVersion") and has("kind"))' \
          "$file")"

        if [[ -n "$rendered" ]]; then
          printf '%s\n---\n' "$rendered" >> "$tmp"
          resources=$((resources + 1))
        fi
      done

      if (( resources == 0 )); then
        echo "No plain Kubernetes manifests to validate."
        exit 0
      fi

      validate-rendered "$tmp"
    '';

    validate-helm.exec = ''
      set -euo pipefail
      cd "$DEVENV_ROOT"

      mapfile -t charts < <(find k8s -name Chart.yaml -print | sort)

      for chart in "''${charts[@]}"; do
        directory="''${chart%/Chart.yaml}"
        release="$(basename "$directory")"

        echo "==> helm lint $directory"
        helm lint --strict "$directory"

        echo "==> helm template $directory"
        helm template "$release" "$directory" --include-crds | validate-rendered
      done
    '';

    validate-flux.exec = ''
      set -euo pipefail
      cd "$DEVENV_ROOT"

      mapfile -d "" -t files < <(
        grep -rlZ \
          -E '^(apiVersion: (source|kustomize|helm|notification|image)\.toolkit\.fluxcd\.io/|kind: (GitRepository|OCIRepository|Bucket|Kustomization|HelmRelease|Alert|Provider|Receiver|ImageRepository|ImagePolicy|ImageUpdateAutomation)$)' \
          k8s --include='*.yaml' --include='*.yml' || true
      )

      if (( ''${#files[@]} == 0 )); then
        echo "No Flux resources to validate."
        exit 0
      fi

      validate-kubernetes "''${files[@]}"
    '';
  };
}
