{
  description = "ykube — homelab GitOps repo. Dev shell with the k8s/argo/rke2 bootstrap toolchain.";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = {
    self,
    nixpkgs,
    flake-utils,
  }:
    flake-utils.lib.eachDefaultSystem (system: let
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfreePredicate = pkg:
          builtins.elem (nixpkgs.lib.getName pkg) ["vault"];
      };
    in {
      devShells.default = pkgs.mkShell {
        packages = with pkgs; [
          # Core k8s
          kubectl
          kubernetes-helm
          kustomize
          k9s

          # ArgoCD
          argocd
          cloudflared

          # Bootstrap (bootstrap/) and host installs (ynix, nixos-anywhere)
          go-task # Taskfile runner — orchestrates the bootstrap/ stages
          nixos-anywhere
          shellcheck
          kind # blueprints/charts/tenant/tests (tenant boundary on a throwaway cluster)

          # Cilium
          cilium-cli
          hubble

          # Vault
          vault

          # YAML / JSON tooling
          yq-go
          jq

          # Misc useful
          git
          curl
          openssl
        ];
      };
    });
}
