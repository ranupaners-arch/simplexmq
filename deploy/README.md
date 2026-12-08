# Deploy relay SimpleX ke VPS

Relay pribadi: SMP (pesan) di `smp.kukerjain.dev:5223` dan XFTP (file/foto/voice note) di `xftp.kukerjain.dev:5443`.

## Alur

1. Push ke `main` (atau jalankan manual lewat **Actions → deploy → Run workflow**).
2. Job `build` mem-build image dari `Dockerfile` di repo ini (build-arg `APP` dan `APP_PORT`, sama seperti workflow resmi), lalu push ke GHCR:
   - `ghcr.io/ranupaners-arch/simplexmq-smp-server:{sha,latest}`
   - `ghcr.io/ranupaners-arch/simplexmq-xftp-server:{sha,latest}`
3. Job `deploy` SSH ke VPS dan menjalankan `docker compose pull && docker compose up -d` di `/opt/simplex`. Tidak ada build di VPS.

## Di VPS

- Folder: `/opt/simplex` (`docker-compose.yml` = salinan `deploy/docker-compose.yml`).
- Secret (password create-queue) hanya di `/opt/simplex/.env` dan `/opt/simplex/CREDENTIALS` (chmod 600). Contoh format: `deploy/.env.example`.
- Data, key, dan fingerprint server ada di `smp_configs/`, `smp_state/`, `xftp_configs/`, `xftp_state/`, `xftp_files/`. Jangan dihapus, kalau hilang fingerprint berubah dan alamat server di app harus diganti.
- Port XFTP diubah ke 5443 di `xftp_configs/file-server.ini` (default 443 bentrok Nginx).
- Key SSH deploy (`simplexmq-deploy`) di `authorized_keys` dibatasi forced command, hanya bisa pull + up di `/opt/simplex`.

## Secret repo

`VPS_SSH_KEY`, `VPS_HOST`, `VPS_USER`, `VPS_KNOWN_HOSTS` (host key VPS supaya tidak asal percaya).

## Update ke rilis upstream baru

Merge tag rilis dari `simplex-chat/simplexmq` ke `main` (cek catatan rilis soal migrasi data), lalu push.
