# fleet

[![NixOS](https://img.shields.io/badge/NixOS-26.05-205EA6?style=flat-square&logo=nixos&logoColor=white)](https://nixos.org)
[![nix-darwin](https://img.shields.io/badge/nix--darwin-26.05-1C1B1A?style=flat-square&logo=apple&logoColor=white)](https://github.com/lnl7/nix-darwin)
[![Home Manager](https://img.shields.io/badge/Home%20Manager-26.05-66800B?style=flat-square)](https://github.com/nix-community/home-manager)
[![sops-nix](https://img.shields.io/badge/secrets-sops--nix-BC5215?style=flat-square)](https://github.com/Mic92/sops-nix)
[![Tailscale](https://img.shields.io/badge/network-Tailscale-24837B?style=flat-square&logo=tailscale&logoColor=white)](https://tailscale.com)

Single flake configuring my machines over Tailscale.

| Host | Platform | Role |
| --- | --- | --- |
| `rgo-desktop` | NixOS (`x86_64-linux`) | Main desktop (Hyprland + gaming) and bootable `headless` remote-coding mode |
| `rgo-laptop` | macOS (`aarch64-darwin`) | Daily laptop (nix-darwin + Home Manager + Homebrew + AeroSpace) |
| `rgo-vps` | NixOS (`x86_64-linux`) | Production services, containers, and backups (`deploy-rs`) |

## Layout

```text
flake.nix   inputs, host wiring, checks, and deploy-rs config
hosts/      per-machine configuration and hardware definitions
modules/    shared OS-agnostic app, core, profile, service, and hosting modules
packages/   local packages and overlays
secrets/    sops-nix encrypted files and key wiring
tests/      contract tests for backup, vault publishing, and database roles
tools/      rebuild-wizard (`rebuild`), `rgo-doctor`, and NAS ACL tooling
```

## Day-to-day commands

```bash
rebuild                     # build & switch this machine (skips activation if unchanged)
rebuild update              # update flake inputs, rebuild, refresh CLIs and Homebrew
rebuild vps                 # deploy-rs to rgo-vps from either workstation
rebuild secrets             # edit secrets/secrets.yaml with sops (or `rebuild secrets <name>`)

rgo-doctor                  # check this machine's health
rgo-doctor rgo-desktop rgo-laptop rgo-vps  # check the whole fleet over Tailscale SSH

rgo-mode headless           # rgo-desktop: live-switch to headless remote T3 Code mode
rgo-mode desktop            # rgo-desktop: switch back to Hyprland + gaming
```

`rebuild` refuses to run while plaintext secrets exist and never pushes.

## Highlights

- **One repo, three platforms:** shared OS-agnostic modules with per-platform gating, Home Manager integrated on both NixOS and nix-darwin, and declarative Homebrew on macOS.
- **Desktop + headless dual mode:** `rgo-desktop` boots into Hyprland + gaming by default, or into its `headless` specialisation (selectable in `systemd-boot` or live via `rgo-mode headless`) with no GUI, sleep masked, and T3 Code running as a lingering user service.
- **Agent-ready workstations:** unified `AGENTS.md` (with generated per-host facts), pinned + local skills, isolated per-session Xvnc screens (`rgo-space` / `desktop` MCP on Linux), signed-in Brave CDP access (`brave-agent` / `brave` MCP), and two-way Tailscale-only SSH (`ssh rgo-desktop`, `ssh rgo-laptop`, `ssh rgo-vps`, `ssh rgo-nas`).
- **Secrets:** `sops-nix` everywhere; plaintext never enters Git or the Nix store.

## Secrets

Use `rebuild secrets` for personal secrets or `rebuild secrets vps-secrets` for VPS secrets. The personal age key lives at `~/.config/sops/age/keys.txt`; the VPS system key at `/root/.config/sops/age/keys.txt`.

Keep a spare device with a working SOPS key. A new device's key cannot decrypt the existing files until a device with access re-encrypts them for it.

`secrets/vps-secrets-desktop-rekey.yaml` preserves the desktop's encrypted rotation from before the upstream merge. It is not consumed by any service; the active `vps-secrets.yaml` is encrypted for the current desktop key.

## Set up a new desktop

Start from an installed NixOS system with internet access. Keep the spare device available for step 3.

### 1. Clone and apply the config

Use HTTPS because SSH access is not set up yet:

```bash
git clone https://github.com/rodrgds/fleet ~/.config/home
cd ~/.config/home
export NIX_CONFIG="experimental-features = nix-command flakes"
sudo nixos-rebuild switch --flake .#rgo-desktop
```

On replacement hardware, update `hosts/rgo-desktop/hardware-configuration.nix` for the new machine before switching. Secret-dependent services may fail until step 3 is complete. Log out and back in to load the configured environment.

### 2. Create and register an SSH key

```bash
ssh-keygen -t ed25519
cat ~/.ssh/id_ed25519.pub
```

Use the default key path. Register the public key on GitHub twice, as an authentication key and a signing key. Update the key wherever the `personal-website` project uses it, and replace `sshPublicKeys.rgo-desktop` in `modules/constants.nix`. Remove the old desktop key from those places when replacing a machine. Git already uses `~/.ssh/id_ed25519.pub` for signing.

### 3. Set up SOPS using the spare device

Derive this desktop's age identity from its new SSH key. These commands write the private identity to a file without displaying it:

```bash
mkdir -p ~/.config/sops/age
chmod 700 ~/.config/sops/age
umask 077
nix shell nixpkgs#ssh-to-age -c ssh-to-age -private-key \
  -i ~/.ssh/id_ed25519 -o ~/.config/sops/age/keys.txt
nix shell nixpkgs#age -c age-keygen -y ~/.config/sops/age/keys.txt
```

The last command prints the public age recipient. On the spare device, in an up-to-date checkout:

1. Note the old `rgo_desktop` recipient in `secrets/.sops.yaml`, then replace it with the new recipient.
2. Use the spare device's existing SOPS key to rotate every file below. Replace the two placeholders in this command with the public age recipients:

```bash
export SOPS_AGE_KEY_FILE="$HOME/.config/sops/age/keys.txt"
nix shell nixpkgs#sops -c bash -e -c '
  for file in secrets/secrets.yaml secrets/vps-secrets.yaml \
    secrets/hermes-desktop-secrets.yaml; do
    sops rotate --in-place --add-age NEW_DESKTOP_RECIPIENT \
      --rm-age OLD_DESKTOP_RECIPIENT "$file"
  done
'
```

Commit and push the encrypted files and recipient config from the spare device, then pull them on the desktop. Keep the laptop and VPS recipients intact. Verify on the desktop without printing secrets:

```bash
nix shell nixpkgs#sops -c sops decrypt secrets/secrets.yaml > /dev/null
rebuild
rgo-doctor
```

Alternatively, temporarily use the spare device's key locally to do the rotation. Keep it outside the repo with permissions `600`, never display it, and remove the borrowed copy after verifying the desktop's own key works.

### 4. Connect Tailscale

```bash
sudo tailscale up
tailscale status
```

Use `rebuild` for future changes. Run `rebuild vps` after updating the desktop SSH key to apply the new authorized key on the VPS.

## First install

Follow the flake per host. From scratch:

```bash
# macOS
nix run github:lnl7/nix-darwin/nix-darwin-26.05#darwin-rebuild -- switch --flake '.#rgo-laptop'

# NixOS desktop
sudo nixos-install --flake '.#rgo-desktop'

# VPS
nix run github:nix-community/nixos-anywhere -- \
  --flake '.#rgo-vps' --target-host root@<server-ip> \
  --build-on local --no-substitute-on-destination
```

## Troubleshooting

- `homebrew option does not exist`: you are building the wrong host (`rgo-laptop` is macOS, `rgo-desktop` is NixOS).
- `SOPS: failed to decrypt`: check `~/.config/sops/age/keys.txt` exists, matches `secrets/.sops.yaml`, and is `chmod 600`.
- macOS `_nixbld1 does not exist` after a macOS update: see `NixOS/nix#10892`.
- First build takes a long time: normal.
