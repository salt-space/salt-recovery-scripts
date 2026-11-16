#!/usr/bin/env bash
# Offline step: ECIES (secp256k1, eciespy/eciesjs format) decrypt for Ubuntu 24.04,
# then decrypt the keyshard files saved by online_script.sh.
# Run online_script.sh first (online), then this offline.
set -euo pipefail

# Run from the folder this script really lives in, even when started through a symlink
cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")"

VENV="$HOME/ecies-venv"
export TOOL="${TOOL:-./target/debug/salt-recovery-tool}"

# ---- 0. Check the tool, dependencies and keyshard files are ready ----
if [ ! -x "$TOOL" ]; then
  echo "salt-recovery-tool is not set up yet. Run ./online_script.sh first, while online."
  exit 1
fi
if ! "$VENV/bin/python" -c "import ecies, bip_utils, eth_account" 2>/dev/null; then
  echo "Dependencies are missing from $VENV. Run ./online_script.sh while online first."
  exit 1
fi
shopt -s nullglob
SHARDS=(keyshard-*.json)
shopt -u nullglob
if [ "${#SHARDS[@]}" -eq 0 ]; then
  echo "No keyshard-*.json files found here. Run ./online_script.sh first."
  exit 1
fi
for f in ciphertext.txt owner_eoa.txt; do
  if [ ! -s "$f" ]; then
    echo "No $f found here. Run ./online_script.sh first."
    exit 1
  fi
done
# online_script.sh names them keyshard-<mainnet|testnet>-<last 4 of EOA>.json
NETWORK=""
for f in "${SHARDS[@]}"; do
  if [[ "$f" =~ ^keyshard-(mainnet|testnet)- ]]; then
    n="${BASH_REMATCH[1]}"
  else
    echo "$f has no network in its name. Run ./online_script.sh again to fetch the keyshards."
    exit 1
  fi
  if [ -n "$NETWORK" ] && [ "$n" != "$NETWORK" ]; then
    echo "Found both mainnet and testnet keyshard files here. Keep only one network's files, then run again."
    exit 1
  fi
  NETWORK="$n"
done
export NETWORK
echo "==> Network: $NETWORK"
echo "==> Found ${#SHARDS[@]} keyshard file(s) ready to decrypt:"
printf '      %s\n' "${SHARDS[@]}"
echo

# ---- 1. Require the machine to go offline ----
is_online() {
  curl -s --max-time 3 -o /dev/null https://pypi.org ||
  ping -c1 -W2 1.1.1.1 >/dev/null 2>&1
}

echo
echo "Disconnect from the internet now (unplug ethernet / turn off Wi-Fi)."
echo "To skip this check and continue online, type 'o' (or '0') and press Enter."
OVERRIDE=0
while is_online; do
  read -r -p "Still online. Disconnect, then press Enter to re-check (or type 'o' + Enter to override): " ans
  if [[ "$ans" == [oO0] ]]; then
    echo
    echo "!! WARNING: continuing ONLINE is a serious risk."
    echo "!! The owner private key or seed phrase and the Salt account private key will be"
    echo "!! handled on a machine connected to the internet, where they could be stolen."
    read -r -p "Type Y to continue online anyway, or anything else to go back: " confirm
    if [[ "$confirm" == [yY] || "$confirm" == [yY][eE][sS] ]]; then
      OVERRIDE=1
      echo "!! Proceeding while ONLINE."
      break
    fi
  fi
done
[ "$OVERRIDE" -eq 0 ] && echo "==> Offline confirmed."

# ---- 2. Disable swap so the key cannot be paged to disk ----
if [ -n "$(swapon --show --noheadings)" ]; then
  echo "==> Disabling swap..."
  sudo swapoff -a
fi

# ---- 3. Decrypt (key kept in RAM only) ----
# Prompts are read from the terminal inside Python, so the key never sits in a
# shell variable or environment variable.
echo
"$VENV/bin/python" - <<'EOF'
import glob, os, re, subprocess, sys
from decimal import Decimal, InvalidOperation
from ecies import decrypt
from bip_utils import (Bip39SeedGenerator, Bip39MnemonicValidator,
                       Bip44, Bip44Coins, Bip44Changes,
                       Secp256k1PrivateKey, EthAddrEncoder)
from eth_account import Account

def ask(prompt, default=None):
    with open("/dev/tty") as tty:
        print(prompt, end="", flush=True)
        return tty.readline().strip() or default

# MetaMask derivation path: m/44'/60'/0'/0/i
def eth_chain(seed):
    return (Bip44.FromSeed(seed, Bip44Coins.ETHEREUM).Purpose().Coin().Account(0)
            .Change(Bip44Changes.CHAIN_EXT))

# Show addresses from a seed phrase 10 at a time; return the chosen one's private key.
# Supports an optional BIP39 passphrase and both MetaMask and Ledger Live paths.
def key_from_phrase(phrase):
    passphrase = ask("Passphrase (25th word), or press Enter if none: ", "")
    seed = Bip39SeedGenerator(phrase).Generate(passphrase)
    del passphrase
    while True:
        style = ask("Wallet type - 1) MetaMask  2) Ledger Live [1]: ", "1")
        if style in ("1", "2"):
            break
        print("  Enter 1 or 2.")
    coin = Bip44.FromSeed(seed, Bip44Coins.ETHEREUM).Purpose().Coin()
    if style == "1":   # m/44'/60'/0'/0/i
        chain = coin.Account(0).Change(Bip44Changes.CHAIN_EXT)
        node = lambda i: chain.AddressIndex(i)
        path = lambda i: f"m/44'/60'/0'/0/{i}"
    else:              # m/44'/60'/i'/0/0
        node = lambda i: coin.Account(i).Change(Bip44Changes.CHAIN_EXT).AddressIndex(0)
        path = lambda i: f"m/44'/60'/{i}'/0/0"
    shown = 0
    while True:
        for i in range(shown, shown + 10):
            addr = node(i).PublicKey().ToAddress()
            mark = "   <- owner EOA" if addr.lower() == expected.lower() else ""
            print(f"  {i + 1:>3})  {path(i):<18}  {addr}{mark}")
        shown += 10
        while True:
            choice = ask(f"Pick your address (1-{shown}) or 'n' for more: ", "").lower()
            if choice == "n":
                break
            if choice.isdigit() and 1 <= int(choice) <= shown:
                return node(int(choice) - 1).PrivateKey().Raw().ToHex()
            print(f"  Enter a number from 1 to {shown}, or 'n'.")

# The key or seed phrase is shown as it is typed (this machine is offline), then
# checked against the owner EOA saved by online_script.sh
with open("owner_eoa.txt") as fh:
    expected = fh.read().strip()
while True:
    entry = " ".join(ask("Owner private key (hex) or seed phrase: ", "").split())
    if " " in entry:
        phrase = entry.lower()
        if not Bip39MnemonicValidator().IsValid(phrase):
            print("  This is not a valid seed phrase. Try again.")
            continue
        sk = key_from_phrase(phrase)
        del phrase
    else:
        sk = entry.removeprefix("0x")
    del entry
    try:
        owner = EthAddrEncoder.EncodeKey(Secp256k1PrivateKey.FromBytes(bytes.fromhex(sk)).PublicKey())
    except Exception:
        print("  This is not a valid private key. Try again.")
        continue
    if owner.lower() == expected.lower():
        break
    print(f"  This key is for {owner}, not the owner EOA {expected}. Try again.")
print(f"This key matches the owner EOA {owner}\n")

# Saved by online_script.sh, since it is too long to type here
with open("ciphertext.txt") as fh:
    ct_hex = fh.read().strip().removeprefix("0x")
try:
    pt = decrypt(sk, bytes.fromhex(ct_hex))
except Exception as e:
    sys.exit(f"Decryption failed: {e}")

try:
    text = pt.decode("utf-8").strip()
except UnicodeDecodeError:
    sys.exit("Decrypted data is not text; is this the right key and ciphertext?")
words = " ".join(text.split()).lower()

# Plaintext is either a BIP39 mnemonic or a raw hex seed
if Bip39MnemonicValidator().IsValid(words):
    seed = Bip39SeedGenerator(words).Generate()   # no passphrase (MetaMask default)
    kind = "BIP39 mnemonic"
else:
    try:
        seed = bytes.fromhex(text.removeprefix("0x"))
        kind = "raw hex seed"
    except ValueError:
        sys.exit("Plaintext is neither a valid BIP39 mnemonic nor a hex seed.")

# The seed and keys are never printed or written to disk
print(f"\nDecrypted a {kind}. It was kept in memory only.")

# Robo EOAs 1-3 are always indexes 0-2 on the agreed path m/44'/60'/0'/0/i
chain = eth_chain(seed)
eoas = [("Owner", sk, owner)]
for i in range(3):
    node = chain.AddressIndex(i)
    eoas.append((f"Robo {i + 1}", node.PrivateKey().Raw().ToHex(), node.PublicKey().ToAddress()))
del pt, text, words, seed, chain, node

tool = os.environ["TOOL"]
ADDR = re.compile(r"\b0x[0-9a-fA-F]{40}\b")
shards = sorted(glob.glob("keyshard-*.json"))

def shard_files(addr):
    # online_script.sh names files keyshard-<network>-<last 4 of EOA>.json (plus -2, -3... on a clash)
    pat = re.compile(rf"keyshard-(?:mainnet|testnet)-{addr[-4:]}(-\d+)?\.json", re.IGNORECASE)
    return [f for f in shards if pat.fullmatch(f)]

def run(key, *args):
    # The tool reads the key from SRT_PRIVATE_KEY, keeping it off the command line
    return subprocess.run([tool, "decrypt", *args], env=dict(os.environ, SRT_PRIVATE_KEY="0x" + key),
                          capture_output=True, text=True)

# --list on Robo 1's keyshard reports the account being recovered and its public key
_, robo1_sk, robo1_addr = eoas[1]
r = None
for f in shard_files(robo1_addr):
    r = run(robo1_sk, "--in", f, "--list")
    if r.returncode == 0:
        break
if r is None:
    sys.exit("No keyshard file matches Robo 1. Did online_script.sh fetch Robo address 1?")
if r.returncode != 0:
    sys.exit(f"Listing Robo 1's keyshard failed:\n{(r.stderr or r.stdout).strip()}")
m = ADDR.search(r.stdout)
pub = re.search(r"public_key=(0x[0-9a-fA-F]{66})\b", r.stdout)
if not m or not pub:
    sys.exit(f"Could not read the account and public key from the --list output:\n{r.stdout.strip()}")
pub = pub.group(1)
print(f"\nStarting the keyshard decrypt process for {m.group(0)}")
print(f"  public key {pub}\n")

# Decrypted shares go to RAM only (tmpfs), in a folder only this user can read
share_dir = os.environ.get("SHARE_DIR", "/dev/shm/salt-shares")
os.umask(0o077)
try:
    os.makedirs(share_dir, mode=0o700, exist_ok=True)
except OSError as e:
    sys.exit(f"Can't create {share_dir}: {e}")
if os.stat(share_dir).st_uid != os.getuid():
    sys.exit(f"{share_dir} is owned by another user; remove it and run again.")
os.chmod(share_dir, 0o700)

# Decrypt each EOA's keyshard with that EOA's own key -> share_dir/share-XXXX.json
failed, matched, shares = 0, set(), []
for label, key, addr in eoas:
    files = shard_files(addr)
    matched.update(files)
    if not files:
        failed += 1
        print(f"  !! {label}: no keyshard-{os.environ['NETWORK']}-{addr[-4:]}.json found")
        continue
    for f in files:
        out = os.path.join(share_dir, "share-" + f[len("keyshard-"):])
        r = run(key, "--in", f, "--public-key", pub, "--out", out)
        if r.returncode == 0:
            shares.append(out)
            print(f"  {label}: {f} -> {out}")
            break
    else:
        failed += 1
        print(f"  !! {label}: decrypting {', '.join(files)} failed: {(r.stderr or r.stdout).strip()}")
del sk, eoas, key, robo1_sk

for f in sorted(set(shards) - matched):
    print(f"  !! WARNING: {f} did not match any EOA and was not decrypted")

if failed:
    print(f"\n!! {failed} of 4 keyshard(s) failed to decrypt; trying to reconstruct with the {len(shares)} that worked.")
else:
    print(f"\nAll 4 keyshards decrypted to {share_dir} (RAM only, gone on reboot).")
if not shares:
    sys.exit("No shares to reconstruct from.")

# Reconstruct the account's private key at the root path "m"
cmd = [tool, "reconstruct"]
for s in shares:
    cmd += ["--share", s]
r = subprocess.run(cmd + ["--path", "m"], capture_output=True, text=True)
if r.returncode != 0:
    sys.exit(f"\nReconstruct failed:\n{(r.stderr or r.stdout).strip()}")
# The private key itself is never shown
print(f"\nSalt account private key (path m) derived for {m.group(0)}.")

print("\nChild account private keys can also be derived by changing the --path used in")
print(f"'{os.path.basename(tool)} reconstruct', but doing so is out of scope of this script.")
print(f"\nShares are still in {share_dir}. Delete them when finished with: rm -rf {share_dir}")

# ---- 4. Sign an ETH transfer to the owner EOA, offline ----
# Testnet (chosen in online_script.sh) -> Sepolia; Mainnet -> Ethereum mainnet
TX_NETWORKS = {
    "sepolia": {"name": "Sepolia", "chain_id": 11155111, "value": 10**17,   # 0.1 ETH
                "amount": "0.1", "explorer": "https://sepolia.etherscan.io"},
    "mainnet": {"name": "Ethereum mainnet", "chain_id": 1, "value": 5 * 10**14,  # 0.0005 ETH
                "amount": "0.0005", "explorer": "https://etherscan.io"},
}
GAS_LIMIT = 21000           # plain ETH transfer

# The network comes from the keyshard file names (checked in step 0)
tx_key = "mainnet" if os.environ["NETWORK"] == "mainnet" else "sepolia"
NET = TX_NETWORKS[tx_key]
CHAIN_ID, VALUE_WEI, AMOUNT, EXPLORER = NET["chain_id"], NET["value"], NET["amount"], NET["explorer"]

keys = set(re.findall(r"(?<![0-9a-fA-F])(?:0x)?([0-9a-fA-F]{64})(?![0-9a-fA-F])", r.stdout))
if len(keys) != 1:
    sys.exit("\nCould not find a single private key in the reconstruct output; no transaction signed.")
acct = Account.from_key("0x" + keys.pop())
del keys
print(f"\n==> Preparing a {NET['name']} transaction from {acct.address}")
if acct.address.lower() != m.group(0).lower():
    print(f"!! WARNING: this key's address is not the recovered account {m.group(0)}")

def ask_gwei(prompt, default):
    while True:
        try:
            v = Decimal(ask(f"{prompt} in gwei [{default}]: ", default))
            if v > 0:
                return int(v * 10**9)
        except InvalidOperation:
            pass
        print("  Enter a positive number.")

# The ETH always goes to the owner EOA
to = owner
print(f"Sending {AMOUNT} ETH to the owner EOA {to}")

# Offline, so the nonce and fees can't be looked up here
print(f"\nSalt account: {acct.address}")
print("The Salt account nonce is the number of transactions already sent from the Salt account.")
print(f"Look it up on {EXPLORER} from a computer with internet access (0 if never used).")
print("For example, if the last outgoing transaction shows Nonce 4, enter 5.")
while True:
    n = ask("Salt account nonce (press i for further instructions): ", "")
    if n.isdigit():
        nonce = int(n)
        break
    if n.lower() == "i":
        print(f"""
  On a computer with internet access:
  1. Go to {EXPLORER} and search for the Salt account {acct.address}
  2. Open the Transactions tab and look for transactions labelled OUT.
     - No OUT transactions: the nonce is 0.
     - Otherwise, click the most recent OUT transaction, then More Details,
       and find the Nonce field. The Salt account nonce is that number plus 1.
  For example, if the last outgoing transaction shows Nonce 4, enter 5.
""")
        continue
    print("  Enter a whole number, or i for instructions.")
max_fee = ask_gwei("Max fee per gas", "20")
tip = min(ask_gwei("Max priority fee per gas", "2"), max_fee)

tx = {"type": 2, "chainId": CHAIN_ID, "nonce": nonce, "to": to, "value": VALUE_WEI,
      "gas": GAS_LIMIT, "maxFeePerGas": max_fee, "maxPriorityFeePerGas": tip}
print(f"""
  Network      {NET['name']} (chain ID {CHAIN_ID})
  From         {acct.address}
  To           {to}
  Amount       {AMOUNT} ETH
  Nonce        {nonce}
  Gas limit    {GAS_LIMIT}
  Max fee      {Decimal(max_fee) / 10**9} gwei (priority {Decimal(tip) / 10**9} gwei)
  Max cost     {Decimal(VALUE_WEI + GAS_LIMIT * max_fee) / 10**18} ETH (amount + max gas)""")
if tx_key == "mainnet":
    print("\n!! This is a MAINNET transaction: it spends real ETH once broadcast.")
if ask("\nSign this transaction? [y/N]: ", "n").lower() != "y":
    sys.exit("Not signed.")

signed = Account.sign_transaction(tx, acct.key)
del acct
raw = "0x" + bytes(getattr(signed, "raw_transaction", None) or signed.rawTransaction).hex()
tx_file = os.path.abspath(f"signed-tx-{tx_key}-nonce{nonce}.txt")
with open(tx_file, "w") as fh:
    fh.write(raw + "\n")
os.chmod(tx_file, 0o644)   # not secret: it holds a signed transaction, not the key

print(f"\nThe Salt account private key was used to create a signed transaction, saved to {tx_file}")
print(f"Transaction hash: 0x{bytes(signed.hash).hex()}")
print("\nCopy that file to a computer with internet access, then paste its contents into")
print(f"  {EXPLORER}/pushTx")
print("to broadcast it. (Use the matching site: sepolia.etherscan.io for Sepolia, etherscan.io for mainnet;")
print("the other one will reject the transaction.)")
EOF

echo
echo "Done."
echo "Swap is still off; re-enable later with: sudo swapon -a"