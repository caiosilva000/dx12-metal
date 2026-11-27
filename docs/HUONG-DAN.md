# Hướng dẫn chơi game Steam bằng dx12-metal (tiếng Việt)

## Đã làm sẵn cho bạn

- Hai "công cụ tương thích" (Steam Play tool) đã được cài vào Steam (không cần quyền admin):
  - **Metal via Direct3D 11 (DXMT, stable)**: chế độ **ổn định**. Game chạy bằng Direct3D 11 → Metal.
    Expedition 33 chạy được, không văng (khoảng 9–10 khung hình/giây, cấu hình Low, 1728×1117).
  - **D3D12 -> Metal 4 (dx12-metal, experimental)**: lớp D3D12 → Metal 4 của chúng ta. **Còn thử
    nghiệm**: Expedition 33 đã chạy 5 phút không văng (công cụ tự thêm `-rdgtransientallocator=0`
    cho game Unreal). Một số shader Nanite bị bỏ qua nên hình có thể thiếu chi tiết; chưa ai
    nhìn tận mắt hình ảnh ở chế độ này.
- Cài đặt đồ hoạ của Expedition 33 đã được hạ xuống Low, cửa sổ 1728×1117 (bản cũ được lưu
  thành `GameUserSettings.ini.bak`).

## Cách chơi (làm một lần)

1. **Thoát Steam hoàn toàn** rồi mở lại **theo cách bạn vẫn mở để dùng NotProton** (NotProton
   cần được bật thì Steam mới hiện mục Compatibility cho game Windows).
2. Trong Thư viện (Library): chuột phải **Clair Obscur: Expedition 33** → **Properties** →
   **Compatibility**.
3. Tích **Force the use of a specific Steam Play compatibility tool** và chọn
   **Metal via Direct3D 11 (DXMT, stable)**.
4. Bấm **Play**. Lần đầu sẽ chậm hơn (dựng prefix, biên dịch shader).

Muốn thử lớp DX12 của chúng ta thì chọn **D3D12 -> Metal 4 (dx12-metal, experimental)** ở bước 3.

## Nếu có lỗi

- **"OS Error 260"** khi bấm Play: game đang có Launch Options dạng `TÊN=giá_trị ... %command%`
  (ví dụ `MTL_HUD_ENABLED=1 WINEMSYNC=1 %command%`). Steam trên Mac không chạy được kiểu đó với
  công cụ của chúng ta. Vào Properties → General → **Launch Options** và **xoá trống** ô đó.
  Muốn bật HUD của Metal thì thêm dòng `D3D12METAL_HUD=1` vào file
  `~/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal/d3d12-metal.conf`.

- Nhật ký (log): `~/projects/protium-release/logs/1903340.log` và
  `~/projects/protium-release/logs/steam-tool.log`.
- Cài lại các công cụ (ví dụ sau khi Steam cập nhật):

```bash
~/dx12-metal/tools/install_steam_tool.sh
```

- Chạy thử không cần Steam bấm Play (Steam vẫn phải đang mở và đăng nhập):

```bash
~/dx12-metal/tools/run_game.sh 1903340
```

## Bộ nhớ (RAM)

- Mặc định game được giữ quanh **80% RAM** của máy (bộ nhớ đồ hoạ tự co lại khi game dùng nhiều).
  Đổi tỉ lệ bằng biến `D3D12MTL_RAM_PERCENT` (ví dụ 70), đặt trong file
  `~/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal/d3d12-metal.conf`
  dưới dạng `export D3D12MTL_RAM_PERCENT=70`.

## Thiết lập Unreal tự động (game UE như Expedition 33)

Mỗi lần bấm Play, công cụ tự ghi vài dòng vào `Engine.ini` của game trong prefix riêng
(`.../AppData/Local/<TênDựÁn>/Saved/Config/Windows/Engine.ini`, mục `[SystemSettings]`).
Nếu bạn đã tự đặt cùng biến đó thì giá trị của bạn được giữ nguyên.

- `r.PostProcessing.PreferCompute=1` và `r.LUT.UpdateEveryFrame=1`: sửa lỗi **màn hình đen khi
  vào game** (bảng màu LUT của UE cần geometry shader, lớp DX12 chưa hỗ trợ).
- `r.Bloom.CacheKernel=0`, `r.Bloom.AsyncCompute=0`: tránh lỗi bloom loá trắng thỉnh thoảng gặp.
- `r.RDG.AsyncCompute=0`: tránh lỗi Lumen phủ hoa văn ô vuông và ám màu.
- `r.DynamicGlobalIlluminationMethod=0`, `r.ReflectionMethod=2` (chỉ trên chip M1): tắt Lumen (game vẫn bật Lumen kể cả ở Low); ở Low 1080p native tăng từ 13,9 lên 23,7 FPS.
- `r.Nanite=0` (chỉ trên chip M1): M1 không vẽ được Nanite, nên tắt đi để hiện địa hình đang bị thiếu.
- `r.Shadow.Virtual.MaxPhysicalPages=2048`, `r.Streaming.PoolSize=1500` (máy 16 GB RAM trở xuống):
  bớt khoảng 1,3 GB bộ nhớ đồ hoạ.

Muốn giảm RAM thêm: trong game vào **Settings → Graphics**, hạ Texture, Shadows, Global
Illumination xuống Medium hoặc Low. Phần lớn RAM còn lại (khoảng 7–8 GB) là bộ nhớ CPU của chính
game, lớp đồ hoạ không giảm được phần đó.

## Lưu ý

- Máy M1 không có phép toán nguyên tử 64-bit trên GPU, thứ mà Nanite của Unreal Engine 5 cần.
  Vì vậy chế độ DX12 phải bỏ qua một số shader, và đây là lý do chính khiến nó chưa ổn định.
- Prefix (ổ C: ảo) của game nằm riêng ở `~/projects/protium-release/compatdata/1903340`,
  không đụng tới dữ liệu của NotProton.
