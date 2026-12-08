# SimpleXMQ — versi Ranupane

Fork pribadi server SimpleX SMP dan XFTP milik Ranupane Rimba Argana, dipakai sebagai relay
pesan dan file pribadi. Berbasis proyek upstream
[simplex-chat/simplexmq](https://github.com/simplex-chat/simplexmq); terima kasih untuk tim SimpleX.

## Build dan deploy

Setiap push ke `main` menjalankan GitHub Actions `deploy`:

1. Job build membuat image Docker server SMP dan XFTP, lalu push ke GHCR:
   `ghcr.io/ranupaners-arch/simplexmq-smp-server` dan `ghcr.io/ranupaners-arch/simplexmq-xftp-server`.
2. Job deploy menarik image itu di VPS dan me-restart container. Tidak ada build di VPS.

Contoh compose ada di [`deploy/`](deploy/). Secret server hanya disimpan di VPS.

## Lisensi

[AGPL-3.0](LICENSE).
