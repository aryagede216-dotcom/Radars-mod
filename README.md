# RadarHook (Metal) — ubah radar bulat GTA SA / ReSA iOS

Belum dikompilasi atau diuji oleh penulis. Hook Metal bergantung pada cara client menggambar radar,
jadi ada tahap "temukan draw call radar" sebelum aturan bisa dipasang.

## 1. Build (tanpa Mac: pakai GitHub Actions)
1. Buat repo GitHub, upload isi folder ini (termasuk `.github/workflows/build.yml`).
2. Tab Actions > build-dylib > Run workflow. Unduh artifact `RadarHook.dylib`.
   (Di Mac: `bash build.sh`)

## 2. Suntik ke IPA
Sideloadly: Advanced Options > Inject dylibs/frameworks > pilih `RadarHook.dylib`. (ESign/TrollStore juga bisa.)

## 3. Temukan draw call radar (mode discover)
1. Jalankan game, masuk ke server, diam di tempat ~1 menit.
2. Buka app Files > folder game > `radar_hook_log.txt` (dan `radar_hook.json` dibuat otomatis).
3. Cari baris dengan `vp=` atau `sc=` di kiri-bawah layar dan `tex0=` kecil yang cocok dengan radar.
   Kirim isi log itu ke saya agar aturannya bisa dibuatkan.

### Cara cepat tanpa log: bisect
Di `radar_hook.json` isi `"debugSkip": {"from": 100, "to": 120}`, jalankan game, lihat apakah mask bulat hilang.
Persempit rentang sampai tinggal satu nomor draw. Nomor itu adalah draw call mask radar.

## 4. Pasang aturan (mode apply)
Contoh: lewati draw call mask bulat
```json
{ "mode": "apply",
  "rules": [ { "name": "mask", "texW": 256, "texH": 256, "vpRegion": [0,0.5,0.4,1], "action": "skip" } ] }
```
Aksi lain: `"action": "scissor", "scissor": [x, y, w, h]` (ternormalisasi 0..1, titik asal kiri-atas)
untuk memotong gambar radar menjadi persegi panjang.

Mode `"off"` menonaktifkan semua hook.

## Risiko
- Memodifikasi client bisa melanggar aturan server dan memicu ban.
- Aturan yang salah bisa membuat layar glitch; ubah mode ke `"off"` untuk mengembalikan.
- Update client mengubah draw call, aturan perlu disesuaikan lagi.
