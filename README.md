# Panel — Multi-Arch & Multi-OS Deployment Suite

Bộ script triển khai panel máy chủ web/ứng dụng cho **Ubuntu** (đơn lẻ trên **ARM64** và mở rộng **ARM64 + AMD64**) cùng bộ **AllInOne** chạy đa họ Linux và đa kiến trúc.

> Lưu ý: Repo hiện có thể đang trong quá trình đồng bộ lại tên file và cấu trúc nhánh/thư mục. Các lệnh mẫu dưới đây dùng placeholder `<ten-script>.sh` — Bro chỉ cần thay đúng tên file đã đồng bộ trong repo (`xuanhuytkv/panel`) khi chạy thực tế.

---

## Tổng quan 3 nhánh triển khai

| Nhánh / Bộ cài | Hệ điều hành mục tiêu | Kiến trúc hỗ trợ | Phù hợp khi nào |
| :--- | :--- | :--- | :--- |
| **1. Bản cài đơn lẻ (Ubuntu ARM)** | Ubuntu | `arm64` (`aarch64`) | Chạy từng panel độc lập trên máy chủ/VM Ubuntu ARM đã kiểm thử sẵn |
| **2. Bản Ubuntu ARM + AMD** | Ubuntu | `arm64` & `amd64` (`x86_64`) | Chạy trên cả máy chủ/VM Ubuntu ARM lẫn x86_64/AMD64 |
| **3. Bản AllInOne (Đa OS & Đa Arch)** | Ubuntu, Debian, RHEL/AlmaLinux/Rocky/Fedora, openSUSE, Arch | `arm64` & `amd64` (`x86_64`) | Cần 1 entrypoint (`install.sh`) chọn 1 trong 5 panel trên nhiều họ Linux |

---

## Danh sách 5 Panel cốt lõi

1. **PHP 5.3** — Môi trường PHP đời cũ (tương thích hệ thống legacy), ưu tiên chạy trên các bản OS thấp/ổn định để hạn chế xung đột thư viện.
2. **PHP 8.5** — Stack PHP 8.5 hiện đại cho ứng dụng web/hosting.
3. **PHP 8.6** — Phiên bản PHP 8.6 mới, ưu tiên chạy trên các bản OS mới hơn để đủ thư viện/toolchain tương thích.
4. **Laravel Rust** — Môi trường triển khai ứng dụng/API Rust kết hợp web proxy, database và dịch vụ nền.
5. **Laravel Go** — Môi trường triển khai ứng dụng/API Go kết hợp web proxy, database và dịch vụ nền.

---

## Hướng dẫn sử dụng

### 1. Bản cài đơn lẻ cho Ubuntu ARM
Dành cho môi trường Ubuntu `arm64` khi Bro muốn chạy riêng lẻ từng panel:

```bash
git clone https://github.com/xuanhuytkv/panel.git
cd panel
chmod +x *.sh
sudo bash <ten-script-ubuntu-arm>.sh
```

### 2. Bản cho Ubuntu chạy ARM + AMD (`arm64` / `amd64`)
Dành cho máy chủ hoặc máy ảo Ubuntu chạy trên cả hai kiến trúc `arm64` và `x86_64` (`amd64`):

```bash
git clone https://github.com/xuanhuytkv/panel.git
cd panel
chmod +x *.sh
sudo bash <ten-script-ubuntu-arm-amd>.sh
```

### 3. Bản AllInOne (`install.sh`)
Dành cho bộ cài hợp nhất hỗ trợ đa distro và đa kiến trúc (`arm64` / `amd64`), cho phép chọn nhanh 1 trong 5 panel:
- `1`: PHP 5.3
- `2`: PHP 8.5
- `3`: PHP 8.6
- `4`: Rust
- `5`: Go

```bash
git clone https://github.com/xuanhuytkv/panel.git
cd panel
chmod +x install.sh lib/*.sh panels/*.sh 2>/dev/null || chmod +x *.sh
sudo bash install.sh
```

*(Hoặc truyền tham số số `1`–`5` trực tiếp nếu script `install.sh` của Bro hỗ trợ chạy không qua menu tương tác.)*

---

## Khuyến nghị chọn OS & Kiến trúc

- **PHP 5.3:** Nên chọn các bản OS thấp/ổn định (ví dụ Ubuntu LTS thấp hơn hoặc bản tương thích) để giảm lỗi biên dịch và xung đột thư viện hệ thống.
- **PHP 8.5 / PHP 8.6 / Rust / Go:** Nên chọn các bản OS mới hơn để có sẵn gói, trình biên dịch và thư viện phụ thuộc cập nhật.
- Luôn chạy với quyền `root` (`sudo`) và kiểm tra cú pháp trước khi đưa vào vận hành bằng `bash -n <file.sh>`.