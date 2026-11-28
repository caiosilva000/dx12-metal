# Hướng dẫn chơi game Steam bằng dx12-metal (tiếng Việt)

dx12-metal thay `d3d12.dll`/`dxgi.dll` của Wine: game Windows dùng Direct3D 12 sẽ chạy thẳng
trên **Metal 4** của Mac. Tài liệu kỹ thuật đầy đủ (tiếng Anh): [README.md](../README.md).

## Cài đặt (làm một lần)

1. Build và cài layer vào bản sao runtime của Protium (xem phần *Building* trong README):
   ```bash
   cd ~/dx12-metal && make -f x64.mk install
   ```
2. Cài hai "công cụ tương thích" (Steam Play tool) vào Steam, không cần quyền admin:
   ```bash
   ~/dx12-metal/tools/install_steam_tool.sh
   ```
   - **D3D12 -> Metal 4 (dx12-metal, experimental)**: lớp D3D12 → Metal 4 của dự án này. Đây
     là lựa chọn nên dùng.
   - **Metal via Direct3D 11 (DXMT, stable)**: runtime của Protium, game chạy bằng Direct3D 11.
     Chỉ dùng dự phòng cho game nào không chạy được bằng D3D12.
3. **Thoát Steam hoàn toàn rồi mở lại.**
4. Trong Thư viện: chuột phải vào game → **Properties** → **Compatibility** → tích **Force the
   use of a specific Steam Play compatibility tool** → chọn **D3D12 -> Metal 4**.
5. Bấm **Play**. Lần đầu rất lâu (vài phút, CPU chạy hết công suất) vì phải dịch hàng chục nghìn
   shader. Những lần sau shader được lấy từ cache nên vào game nhanh.

## Game đã thử (MacBook Pro M1 Pro 16 GB)

| Game | Kết quả |
|---|---|
| Clair Obscur: Expedition 33 | Chơi được. Cấu hình Low, cửa sổ 1728×1117, MetalFX: **35–40 fps** ở cảnh thoáng, **~13 fps** ở cảnh rất nhiều cây (nhà kính). |
| Lies of P | Chơi được. **27–31 fps**; bật frame generation (FSR 3) thì **45–50 fps** hiển thị. |

## Tuỳ chọn (file `d3d12-metal.conf`)

File: `~/Library/Application Support/Steam/compatibilitytools.d/d3d12-metal/d3d12-metal.conf`.
Mỗi dòng một tuỳ chọn dạng `TÊN=giá_trị`. File được giữ nguyên khi cài lại công cụ.

| Tuỳ chọn | Tác dụng |
|---|---|
| `D3D12METAL_METALFX=1` | **Đang bật.** Thay bộ upscale FSR của game (game dùng AMD FidelityFX như Expedition 33) bằng **MetalFX** của Apple. Nhanh hơn khoảng 10%, hình nét. File gốc của game được giữ thành `.orig` và được trả lại khi bạn tắt tuỳ chọn. |
| `D3D12METAL_NANITE=1` | Bật Nanite cho game UE5 (giả lập atomic 64-bit trên M1). Hình đầy đủ hơn ở cảnh nhiều cây (17.5 fps thay vì 13), nhưng **chưa ổn định**: khoảng một nửa số lần bị treo hoặc thoát khi đang tải. |
| `D3D12METAL_FAST_SHADOWS=1` | Bóng đổ CSM nhẹ hơn. Nên đi kèm Nanite. Không có Nanite thì chỉ nhanh hơn ~6% và mất một số bóng. |
| `D3D12METAL_SSGI_VOXEL=1` | Thử nghiệm: thay GI màn hình của UE5 bằng GI voxel. Tốc độ và hình gần như như cũ. |
| `D3D12METAL_HUD=1` | Hiện HUD hiệu năng của Metal (fps, thời gian GPU, bộ nhớ). |
| `D3D12METAL_RETINA=1` | Cho game độ phân giải Retina thật (nhiều gấp 4 lần pixel, chậm hơn nhiều). |
| `export D3D12MTL_RAM_PERCENT=70` | Giới hạn bộ nhớ đồ hoạ theo % RAM (mặc định 80). |

## Bật/tắt tính năng ngay trong Steam (Launch Options)

Steam trên Mac không nhận kiểu `TÊN=giá_trị %command%`, nhưng nhận được tham số đặt **sau**
`%command%`. Công cụ hiểu các flag bắt đầu bằng `-dxm-`. Chúng chỉ có tác dụng cho lần chạy đó,
được ưu tiên hơn `d3d12-metal.conf`, và được bỏ đi trước khi chạy game.

Cách dùng: chuột phải vào game → **Properties** → **General** → **Launch Options**, gõ ví dụ:

```
%command% -dxm-nanite -dxm-fast-shadows -dxm-hud
```

| Flag | Tác dụng |
|---|---|
| `-dxm-metalfx` / `-dxm-no-metalfx` | Bật/tắt upscale bằng MetalFX (game dùng FidelityFX như Expedition 33) |
| `-dxm-nanite` / `-dxm-no-nanite` | Bật/tắt Nanite (UE5, giả lập atomic 64-bit) |
| `-dxm-fast-shadows` / `-dxm-no-fast-shadows` | Bóng đổ CSM nhẹ thay cho virtual shadow maps (UE5) |
| `-dxm-ssgi-voxel` / `-dxm-no-ssgi-voxel` | GI voxel thử nghiệm thay GI màn hình của UE5 |
| `-dxm-hud` / `-dxm-no-hud` | HUD hiệu năng của Metal |
| `-dxm-retina` | Độ phân giải Retina thật |
| `-dxm-dx11` | Dùng runtime DXMT (Direct3D 11) của Protium thay cho dx12-metal |
| `-dxm-profile` | Ghi thống kê GPU vào log mỗi 2 giây |
| `-dxm-profile-ms=<ms>` | Ghi thêm mọi lần submit chậm hơn `<ms>` mili giây, kèm tên shader |
| `-dxm-no-shader-cache` | Dịch lại toàn bộ shader (rất chậm, chỉ để thử nghiệm) |
| `-dxm-no-typed-offset` | Tắt bản sửa typed buffer (để so sánh) |
| `-dxm-skip=<tên>` | Bỏ qua các pass có tên shader chứa `<tên>` (nhiều tên cách nhau bằng `\|`; `=TÊN` là khớp đúng tên) |
| `-dxm-no-fsync` | Tắt fsync của Wine (chỉ để so sánh; mặc định fsync đang bật) |
| `-dxm-fsync-stats[=<giây>]` | Ghi vào log thống kê các luồng của game ngủ và thức thế nào (mặc định mỗi 10 giây) |
| `-dxm-env:TÊN=giá_trị` | Đặt một biến `D3D12MTL_*`, `D3D12METAL_*`, `MTL_*` hoặc `WINE_FSYNC_*` bất kỳ, ví dụ `-dxm-env:D3D12MTL_SSGI_VOXEL_SIZE=40`. Biến tên khác sẽ bị từ chối. |
| `-dxm-print` | Không chạy game, chỉ ghi kết quả các flag vào `~/projects/protium-release/logs/steam-tool.log` để kiểm tra |

**msync/fsync:** Wine của Protium có sẵn **fsync** và đang bật mặc định. Nó làm đúng việc của
msync: event, semaphore và mutex nằm trong bộ nhớ chia sẻ, các luồng chờ nhau mà không phải đi qua
wineserver. Bản msync của CrossOver cần một bản Wine khác. Runtime của Protium đã được Apple ký với
quyền chạy x86 qua FEX, nên không thể tự build lại mà vẫn giữ quyền đó.

Có thể trộn chung với tham số riêng của game (ví dụ `-windowed`). Flag `-dxm-` gõ sai sẽ được báo
trong log rồi bỏ qua. Muốn quay về như cũ thì xoá trống ô Launch Options.

## Nếu có lỗi

- **"OS Error 260"** khi bấm Play: ô **Launch Options** của game có dạng `TÊN=giá_trị ...
  %command%`. Steam trên Mac không chạy được kiểu đó với công cụ này. Hãy dùng flag `-dxm-…` đặt
  sau `%command%` (mục trên) hoặc đặt tuỳ chọn trong `d3d12-metal.conf`.
- **Nhật ký (log):**
  - `~/projects/protium-release/logs/<appid>.log` (Expedition 33 là 1903340, Lies of P là 1627720).
    Dòng `fps:` cho biết tốc độ, dòng `GPU error` báo lỗi đồ hoạ.
  - `~/projects/protium-release/logs/steam-tool.log`.
- **Tóm tắt lỗi và báo cáo crash** của game Unreal:
  ```bash
  ~/dx12-metal/tools/game_status.sh 1903340
  ```
- **Chạy thử không cần bấm Play** (Steam vẫn phải đang mở và đăng nhập):
  ```bash
  ~/dx12-metal/tools/run_game.sh 1903340
  ```
- **Cài lại công cụ** (ví dụ sau khi Steam cập nhật):
  ```bash
  ~/dx12-metal/tools/install_steam_tool.sh
  ```

## Thiết lập Unreal tự động

Mỗi lần bấm Play, công cụ ghi vài dòng vào `Engine.ini` của game trong prefix riêng
(`.../AppData/Local/<TênDựÁn>/Saved/Config/Windows/Engine.ini`, mục `[SystemSettings]`):

- mật độ cỏ cây;
- GI và phản chiếu dạng màn hình;
- morph target tính bằng CPU;
- bộ nhớ Nanite và virtual texture nhỏ hơn trên máy 16 GB.

Nếu bạn đã tự đặt cùng biến nào thì giá trị của bạn được giữ nguyên.

## Giới hạn hiện tại

- Chưa có ray tracing (DXR).
- Nanite trên M1 chỉ chạy qua giả lập và chưa ổn định. Từ M2 trở lên GPU có sẵn atomic 64-bit.
- Video cắt cảnh có thể bị màu tím: FFmpeg của Protium thiếu bộ giải mã H.264.
- Frame generation của Expedition 33 chưa bật được. Của Lies of P thì chạy được.
