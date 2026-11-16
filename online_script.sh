#!/usr/bin/env bash
# Online step: set up the Ubuntu machine and build salt-recovery-tool, install
# everything offline_script.sh needs, then fetch the encrypted key shard dumps
# for an owner EOA and 3 robo addresses.
# Requires Ubuntu Server 24.04 LTS, run as root, while connected to the internet.
# Copy offline_script.sh into the folder you run this from; it is moved into
# salt-recovery-tool-main once that folder exists.
set -uo pipefail

VENV="$HOME/ecies-venv"
TOOL="${TOOL:-./target/debug/salt-recovery-tool}"
REPO_ZIP_URL="https://github.com/salt-space/salt-recovery-tool/archive/refs/heads/main.zip"

fail() { echo "!! $1"; exit 1; }

# ---- 0. Set up the Ubuntu machine and build salt-recovery-tool ----
[ "$(id -u)" -eq 0 ] || fail "Run this as root (sudo su)."
. /etc/os-release 2>/dev/null
UBUNTU_MAJOR="${VERSION_ID:-0}"; UBUNTU_MAJOR="${UBUNTU_MAJOR%%.*}"
[ "${ID:-}" = ubuntu ] && [[ "$UBUNTU_MAJOR" =~ ^[0-9]+$ ]] && [ "$UBUNTU_MAJOR" -ge 24 ] && [[ "${VERSION:-}" == *LTS* ]] ||
  fail "Ubuntu 24.04 LTS or a later LTS release is required (found: ${PRETTY_NAME:-unknown})."
START_DIR="$PWD"
[ -f offline_script.sh ] || [ -f salt-recovery-tool-main/offline_script.sh ] ||
  fail "offline_script.sh not found in $PWD. Copy it here first."

if [ -x "$TOOL" ]; then
  echo "==> Setup (0/5): salt-recovery-tool already built here, skipping setup."
elif [ -x "salt-recovery-tool-main/$TOOL" ]; then
  echo "==> Setup (0/5): salt-recovery-tool already built, skipping setup."
  cd salt-recovery-tool-main || fail "Can't enter salt-recovery-tool-main"
else
  echo "==> Setup (1/5): updating package lists..."
  apt-get update || fail "apt-get update failed"
  echo
  # curl, unzip and build-essential (C compiler and linker for cargo) may be missing on a minimal server
  echo "==> Setup (2/5): installing build packages..."
  apt-get install -y curl unzip build-essential pkg-config libwebkit2gtk-4.1-dev libgtk-3-dev \
    librsvg2-dev libayatana-appindicator3-dev libxdo-dev patchelf || fail "Installing build packages failed"
  echo
  echo "==> Setup (3/5): installing Rust..."
  if ! command -v cargo >/dev/null && [ ! -f "$HOME/.cargo/env" ]; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y || fail "Installing Rust failed"
  else
    echo "    Rust is already installed."
  fi
  . "$HOME/.cargo/env" || fail "Can't load $HOME/.cargo/env"
  echo
  echo "==> Setup (4/5): downloading salt-recovery-tool..."
  # Use a zip already copied here (GitHub names it salt-recovery-tool-main.zip), else download
  ZIP=salt-recovery-tool.zip
  [ -f salt-recovery-tool-main.zip ] && ZIP=salt-recovery-tool-main.zip
  if [ -f "$ZIP" ]; then echo "    Using existing $PWD/$ZIP"; else curl --proto '=https' --tlsv1.2 -sSfL -o "$ZIP" "$REPO_ZIP_URL" || fail "Download failed"; fi
  unzip -oq "$ZIP" || fail "Unzipping $ZIP failed"
  cd salt-recovery-tool-main || fail "Can't enter salt-recovery-tool-main"
  echo
  echo "==> Setup (5/5): building salt-recovery-tool (this can take several minutes)..."
  cargo build -p salt-recovery-tool || fail "cargo build failed"
fi
[ -x "$TOOL" ] || fail "Can't find $TOOL after setup."

# offline_script.sh runs from the tool folder, next to the keyshards
if [ "$START_DIR" != "$PWD" ] && [ -f "$START_DIR/offline_script.sh" ] && [ ! -L "$START_DIR/offline_script.sh" ]; then
  mv -f "$START_DIR/offline_script.sh" . || fail "Moving offline_script.sh into $PWD failed"
fi
[ -f offline_script.sh ] || fail "offline_script.sh not found in $PWD."
chmod +x offline_script.sh
echo "==> offline_script.sh is in $PWD"
# Symlink so ./offline_script.sh also works from the folder this was run from
if [ "$START_DIR" != "$PWD" ]; then
  ln -sfn "$PWD/offline_script.sh" "$START_DIR/offline_script.sh" || fail "Creating the offline_script.sh symlink failed"
  echo "==> Linked $START_DIR/offline_script.sh -> $PWD/offline_script.sh"
fi
echo

# ---- 1. Download everything offline_script.sh needs ----
# coincurve (needed by eciespy and bip_utils) only ships ready-made packages up to
# Python 3.13, so use uv to get a self-contained Python 3.13 whatever Ubuntu ships.
UV="$HOME/.local/bin/uv"
echo "==> Installing dependencies (1/3): installing uv (Python installer)..."
if [ ! -x "$UV" ]; then
  curl --proto '=https' --tlsv1.2 -LsSf https://astral.sh/uv/install.sh |
    env UV_INSTALL_DIR="$HOME/.local/bin" UV_NO_MODIFY_PATH=1 sh || fail "Installing uv failed"
else
  echo "    uv is already installed."
fi
echo
echo "==> Installing dependencies (2/3): Python 3.13 environment in $VENV..."
if "$VENV/bin/python" -c 'import sys; sys.exit(sys.version_info[:2] != (3, 13))' 2>/dev/null; then
  echo "    Using the existing Python 3.13 environment."
else
  rm -rf "$VENV"
  "$UV" venv --python 3.13 "$VENV" || fail "Creating $VENV failed"
fi
echo
echo "==> Installing dependencies (3/3): installing eciespy, bip_utils, eth-account..."
"$UV" pip install --python "$VENV/bin/python" --upgrade eciespy bip_utils eth-account &&
  "$VENV/bin/python" -c "import ecies, bip_utils, eth_account" || fail "Python packages failed to install"
echo
echo "==> Dependencies ready."
echo

# ---- 2. Fetch the encrypted keyshards ----

is_address() { [[ "$1" =~ ^0x[0-9a-fA-F]{40}$ ]]; }

# Prompt until a valid address is entered
ask_address() {
  local prompt="$1" addr
  while true; do
    read -r -p "$prompt" addr
    addr="$(echo "$addr" | tr -d '[:space:]')"
    if is_address "$addr"; then
      echo "$addr"
      return
    fi
    echo "  This is not a valid address format." >&2
  done
}

while true; do
  read -r -p "For the account you wish to recover in which Salt environment was it created ? 1) Testnet  2) Mainnet: " net
  case "$net" in
    1|[tT]*) NETWORK="TESTNET"; break ;;
    2|[mM]*) NETWORK="MAINNET"; break ;;
    *) echo "  Enter 1 for Testnet or 2 for Mainnet." >&2 ;;
  esac
done

echo
echo "Enter ADDRESSES only (0x followed by 40 characters). Do NOT enter private keys."
ADDRS=()
LABELS=()

ADDRS+=("$(ask_address "Owner EOA address (not private key): ")")
LABELS+=("Owner EOA")

for i in 1 2 3; do
  ADDRS+=("$(ask_address "Robo $i address (not private key): ")")
  LABELS+=("Robo $i")
done

# Asked here, online, because it is too long to type on the offline machine
echo
while true; do
  read -r -p "Ciphertext (hex): " CIPHERTEXT
  CIPHERTEXT="$(echo "$CIPHERTEXT" | tr -d '[:space:]')"
  CIPHERTEXT="${CIPHERTEXT#0x}"
  if [[ "$CIPHERTEXT" =~ ^[0-9a-fA-F]+$ ]] && (( ${#CIPHERTEXT} % 2 == 0 && ${#CIPHERTEXT} >= 130 )); then
    break
  fi
  echo "  This is not a valid ciphertext format." >&2
done

echo
echo "Network: $NETWORK"
for idx in "${!ADDRS[@]}"; do
  printf "  %-10s %s\n" "${LABELS[$idx]}" "${ADDRS[$idx]}"
done
printf "  %-10s 0x%s...%s\n" "Ciphertext" "${CIPHERTEXT:0:12}" "${CIPHERTEXT: -8}"
read -r -p "Continue with these details? [Y/n]: " ok
[[ "$ok" == [nN]* ]] &&{ echo "Cancelled."; exit 0; }

printf '0x%s\n' "$CIPHERTEXT" > ciphertext.txt || fail "Saving ciphertext.txt failed"
echo "Saved ciphertext to $PWD/ciphertext.txt"
printf '%s\n' "${ADDRS[0]}" > owner_eoa.txt || fail "Saving owner_eoa.txt failed"
echo "Saved owner EOA to $PWD/owner_eoa.txt"

USED=()
FAILED=0
BLANK=0
for idx in "${!ADDRS[@]}"; do
  addr="${ADDRS[$idx]}"
  # The network is in the file name so offline_script.sh knows which chain to sign for
  base="keyshard-$(echo "$NETWORK" | tr '[:upper:]' '[:lower:]')-${addr: -4}"
  out="$base.json"
  # Avoid overwriting if two addresses share the same last 4 characters
  n=2
  while [[ " ${USED[*]:-} " == *" $out "* ]]; do
    out="$base-$n.json"
    n=$((n + 1))
  done
  USED+=("$out")

  echo
  echo "==> ${LABELS[$idx]}: $addr -> $out"
  if "$TOOL" fetch --network "$NETWORK" --eoa "$addr" --out "$out"; then
    # "records": [] means the key shard is blank
    if [ -f "$out" ] && tr -d '[:space:]' < "$out" | grep -q '"records":\[\]'; then
      echo "    !! WARNING: $out has no useful content (\"records\": []). Deleting it."
      rm -f "$out"
      BLANK=$((BLANK + 1))
    else
      echo "    Saved $out"
    fi
  else
    echo "    !! Fetch failed for $addr"
    FAILED=$((FAILED + 1))
  fi
done

echo
if [ "$FAILED" -eq 0 ]; then
  echo "Done. All ${#ADDRS[@]} fetches succeeded."
else
  echo "Done with $FAILED failure(s) out of ${#ADDRS[@]}."
fi
[ "$BLANK" -gt 0 ] && echo "$BLANK key shard(s) were blank and deleted."
[ "$FAILED" -eq 0 ] || exit 1

echo
echo "==> Take the computer offline and then type: ./offline_script.sh"
