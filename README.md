# Salt Account Recovery

Two scripts recover a Salt account's private key and create a signed transaction:

| Script | Runs when | What it does |
|---|---|---|
| `online_script.sh` | Server is **online** | Builds the recovery tool, installs what's needed, downloads your encrypted keyshards |
| `offline_script.sh` | Server is **offline** | Decrypts the keyshards, shows the account's private key, saves a signed transaction file |

---

## 1. Install a fresh Ubuntu server

Install **Ubuntu Server 24.04 LTS** (or a newer LTS) on a computer you can wipe afterwards. Connect it to the internet.

> [!IMPORTANT]
> Once Ubuntu is installed, an **SSH connection** to the server is the simplest way to complete steps 2 and 3.
>
> To complete step 4 onwards you need a **screen and keyboard connected to the server**.[^console] SSH will not work past step 3, because the server goes offline.

## 2. Copy the scripts onto the server

Copy `online_script.sh` and `offline_script.sh` into the `/root` folder.

## 3. Run the online script

Access the server terminal, then run:

```bash
sudo su
cd /root
chmod +x online_script.sh
./online_script.sh
```

The script will update Ubuntu, install the required packages, build the recovery tool, and then ask for:

- **Network:** Which Salt environment created this account originally ? Testnet or Mainnet. This also sets the transaction the offline script signs: Testnet signs on Sepolia, Mainnet signs on Ethereum mainnet.
- **Owner EOA address**
- **Robo addresses 1, 2 and 3**
- **Ciphertext** (it is long, so it is entered here and saved for the offline step)

> [!IMPORTANT]
> **Never enter a private key** in this step: the server is online.

Setup can take several minutes before the questions appear. When the script finishes you will see:

```
==> Take the computer offline and then type: ./offline_script.sh
```

## 4. Take the server offline

> [!CAUTION]
> **Unplug the network cable and turn off Wi-Fi now.**
>
> **Once this server is offline, it must NEVER be connected to the internet again until its disk has been formatted (step 8).**
> It is about to hold the account's private key.

## 5. Run the offline script

```bash
chmod +x offline_script.sh
./offline_script.sh
```

It will ask for:

- **Owner private key or seed phrase.** With a seed phrase, it also asks for your passphrase (press Enter if none) and wallet type (MetaMask or Ledger Live), then lists your addresses 10 at a time: type the number of your address, or `n` for more. Either way, it is checked against the owner EOA address entered in step 3.
- **Salt account nonce:** the number of transactions already sent from the Salt account. The script shows the Salt account address: look it up on [sepolia.etherscan.io](https://sepolia.etherscan.io) (Sepolia) or [etherscan.io](https://etherscan.io) (mainnet) from another computer (0 if never used). For example, if the last outgoing transaction shows Nonce 4, enter 5.
- **Gas fees:** press Enter to use the defaults

It then shows:

- confirmation that the **Salt account private key** was derived (the key itself is not shown)
- the name of the **signed transaction file**, for example `/root/salt-recovery-tool-main/signed-tx-sepolia-nonce0.txt` (or `signed-tx-mainnet-nonce0.txt`)

> [!NOTE]
> The transaction sends ETH to the **owner EOA address**. If you chose **Testnet** in step 3, it sends **0.1 ETH** on the **Sepolia** test network. If you chose **Mainnet**, it sends **0.0005 ETH** on **Ethereum mainnet** (real ETH).

## 6. Copy the transaction file to a USB stick

The transaction file is safe to copy. It does not contain the private key.

```bash
lsblk                                  # find the USB stick, e.g. sdb1
mount /dev/sdb1 /mnt
cp /root/salt-recovery-tool-main/signed-tx-*-nonce*.txt /mnt/
umount /mnt
```

## 7. Broadcast the transaction from another online computer

1. Open the transaction file and copy its contents (starts with `0x`).
2. Go to **[https://sepolia.etherscan.io/pushTx](https://sepolia.etherscan.io/pushTx)** for a Sepolia transaction, or **[https://etherscan.io/pushTx](https://etherscan.io/pushTx)** for a mainnet one.
3. Paste it in and submit.

## 8. Wipe the server

> [!CAUTION]
> **Once the transaction file is copied off, format the server's disk.**
>
> **Do NOT connect it to the internet before it has been formatted.** Once formatted, it is safe to reuse.

---

[^console]: Instead of a screen and keyboard, you can use a remote console such as VNC, as long as it does not use the server's own network connection (otherwise it will drop in step 4, just like SSH). A VNC server running on Ubuntu itself will not work. A console provided from outside the server will, such as a virtual machine host's console (Proxmox, VMware) or a server management port (IPMI, iDRAC, iLO).
