# UDPX: transporte UDP en el puerto 1707

## Instalar o actualizar

On a new or existing installation, open the `menu` and go to **Service control → Install / manage UDPx**. You can also run:

```bash
bash ./udpx-manage.sh install
```

The installer configures the UDPX/UDPA server on UDP 1707 and links it to the existing OpenVPN service on `127.0.0.1:1194/UDP`. It preserves the server key, accounts, PKI and OpenVPN backend. It does not run the full upstream installer, which would create a separate OpenVPN instance and independent network rules.

Port 1707 is reserved for UDPX and excluded from the SocksIP range. SocksIP uses UDP 1195–1706 and 1708–3999. Allow UDP 1707 in your provider and host firewalls if inbound policy requires it. The manager does not modify those inbound rules.

On existing installations, the install command updates the relay and migrates the listener to port 1707. It creates a protected backup and preserves the X25519 identity. If migration fails, it restores the previous state. An in-progress migration must be reverted before updating again.

## Management menu

The UDPX menu allows:

1. Instalar o actualizar el relay.
2. Auditar servicio, clave, backend y puerto 1707.
3. Show public details to enter into Gen.
4. Uninstall UDPX. If a managed port reservation exists, revert that migration first.

Comandos disponibles:

```bash
bash ./udpx-1707.sh audit
bash ./udpx-manage.sh details
# To revert a migration, use the exact backup path reported by the installer:
bash ./udpx-1707.sh rollback RUTA_DEL_RESPALDO
```

A `git pull` alone does not modify an installed service; run the installer to apply an update. The service is enabled to start on VPS boot.

## Gen configuration

UDPX mode wraps an existing OpenVPN connection. In Gen use `OpenVPNMode=7`, the UDPX port reported by the manager (1707), the server public key, and `secure` or `fast` mode. The OpenVPN account and profile still provide authentication; this project does not generate a UDPX profile without username and password. OpenVPN TLS verification remains active.

The implementation is based on commit `c9eaf233b065c2f41dc63d34476b46477d06032e` of the upstream UDPX repo. Messages, logs and CLI help were translated to English; protocol behavior is unchanged and the manager verifies the SHA-256 of this localized build. The protocol uses a 65-byte client greeting: `0x01` for secure mode or `0x03` for fast mode, followed by static and ephemeral X25519 public keys. The server reply is 80 bytes: type `0x02`, 4-byte session ID, 32-byte ephemeral key and 43 bytes of padding. Data packets start with `0x10`. Secure mode encrypts with ChaCha20-Poly1305; fast mode sends the payload without additional UDPX encryption.

The previous handshake (`confirmed-v1`) is not compatible with the UDPX/UDPA protocol. Client apps must implement this protocol and use the current port and public key.

## Limits and verification

The current listener is IPv4. Restarting the relay terminates active sessions and clients must reconnect. Fast mode does not encrypt the UDPX layer. The audit checks listener ownership, managed file integrity, service and backend. It does not by itself prove that an account can log in, browse or connect on every mobile carrier; those checks require a real test from the app.

Historical VPS and client results in the work log are bounded observations, not a guarantee of availability on every carrier or persistence after any reboot.
