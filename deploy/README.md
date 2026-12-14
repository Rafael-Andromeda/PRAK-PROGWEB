# Deploy Kindnesia ke EC2 dan Minikube

CloudFormation membuat VPC, EC2 Amazon Linux 2023 x86_64, dan Elastic IP. Saat EC2 hidup, systemd menjalankan bootstrap dari commit GitHub yang dipilih. Bootstrap memasang Docker dan Minikube, menerapkan manifest Kindnesia dan MySQL, memasang Traefik dan cert-manager, lalu menunggu DNS sebelum meminta sertifikat Let's Encrypt dengan HTTP-01.

Kindnesia memakai image Docker Hub `rafaelandromeda/kindnesia:1.0.0`. ConfigMap mengganti `/var/www/html/config.php` saat Pod berjalan agar aplikasi memakai Service `mysql` dan kredensial dari Secret. Bootstrap memeriksa lokasi aplikasi dan ekstensi `mysqli` di image sebelum deploy. MySQL menyimpan data pada PVC. Data awal berasal dari repo, sandi akun demo publik dinonaktifkan, dan tanggal kampanye contoh yang sudah lewat diperbarui saat inisialisasi. Unggahan aplikasi berada di filesystem Pod. Stack ini ditujukan untuk demo kampanye dan koneksi database.

## Menjalankan

Siapkan AWS CLI dengan akses untuk membuat stack dan sumber dayanya. Jalankan dari root checkout yang memuat folder `deploy/`. Contoh berikut memakai PowerShell. Pilih region yang diizinkan akun AWS dan isikan email ACME milikmu.

```powershell
$region = 'us-east-1'
$stack = 'kindnesia-minikube'
$email = 'email-aktif@example.com'
$domain = 'andromeda.fti.ukdw.ac.id'
$commit = git rev-parse HEAD

aws cloudformation deploy --region $region --stack-name $stack --template-file deploy/cloudformation.yaml --parameter-overrides "SourceCommit=$commit" "Domain=$domain" "AcmeEmail=$email"
aws cloudformation describe-stacks --region $region --stack-name $stack --query 'Stacks[0].Outputs' --output table
```

`SourceCommit` harus sudah tersedia di GitHub. Stack membuat EC2 `t3.medium` dan EBS 30 GiB. EC2, penyimpanan, dan IPv4 publik dapat menimbulkan biaya.

1. Ambil output `ElasticIp`. Minta pengelola DNS kampus mengarahkan record A domain ke IP itu. Konfirmasi dulu kepemilikan record lama. Domain hanya boleh mengarah ke endpoint stack ini untuk validasi HTTP-01, termasuk jika domain memiliki record AAAA.
2. Bootstrap melanjutkan sendiri setelah DNS terlihat. Port 80 dipakai untuk challenge ACME dan port 443 melayani Kindnesia. Status `CREATE_COMPLETE` di CloudFormation menunjukkan infrastruktur sudah dibuat. Status sertifikat dan hasil pemeriksaan aplikasi tersedia di system log EC2.
3. Buka `https://andromeda.fti.ukdw.ac.id/`. Untuk percobaan ACME dengan CA staging, tambahkan `AcmeEnvironment=staging` pada deployment stack baru. Sertifikat staging tidak dipercaya browser secara default.

## Memeriksa hasil

Template tidak membuat IAM role. Untuk melihat progres bootstrap dari AWS Console, pilih instance berdasarkan output `InstanceId`, lalu pilih **Actions → Monitor and troubleshoot → Get system log**. Cari pesan tentang DNS, pengajuan sertifikat, atau URL Kindnesia. Jika lab menyediakan instance profile EC2 yang mendukung Session Manager dan dapat diteruskan ke instance, isikan nama profile tersebut pada parameter `ExistingInstanceProfile`. Setelah terhubung lewat **Connect → Session Manager**, periksa detail dengan perintah berikut.

```bash
sudo journalctl -u kindnesia.service -n 150 --no-pager
sudo -iu ec2-user minikube -p kindnesia kubectl -- -n kindnesia get pods,pvc,ingress,issuer,certificate,order,challenge
```

Untuk bukti tugas, ambil output CloudFormation, status Pod dan `Certificate` dengan `Ready=True`, serta tangkapan layar aplikasi di HTTPS. Untuk menguji sertifikat production dari PowerShell, jalankan `curl.exe -fsS https://andromeda.fti.ukdw.ac.id/index.php -o NUL`.

Bootstrap dijalankan saat instance dibuat atau dinyalakan. Untuk memperbaiki stack lab lama dengan logical ID EC2 `Instance`, lakukan **Update stack** dengan template baru dan isikan commit baru sebagai `SourceCommit`. Tinjau change set. Resource EC2 `AppInstance` akan dibuat dan menggantikan `Instance`, sementara alokasi `PublicIp` dipertahankan. Disk dan data di instance lama akan dihapus. Lakukan pembaruan ini hanya jika deployment lama belum menyimpan data yang diperlukan. Untuk mencoba konfigurasi bootstrap yang berbeda gunakan stack baru. Setiap stack baru mendapat Elastic IP sendiri dan DNS harus mengikuti IP tersebut.

## Menghapus demo

Koordinasikan perubahan DNS kampus sebelum melepas IP. Menghapus stack akan menghapus EC2, disk berisi database, dan Elastic IP. Simpan bukti tugas dan data yang dibutuhkan terlebih dahulu.

```powershell
aws cloudformation delete-stack --region $region --stack-name $stack
aws cloudformation wait stack-delete-complete --region $region --stack-name $stack
```
