# GPU Acceleration in the Guest

Upstream issue Lakr233/vphone-cli#22 asks two things: why a Metal check run
inside the guest printed `device: (null)`, and why a guest whose apps do get
Metal is still laggy for a while after every boot. This note answers both from
measurements taken on 2026-10-04: macOS 27.0.1 (26A434), Apple M5 Pro,
cloudOS 26.4 (23E5207q) kernel, iPadOS 26.6.2 (23G90) userland, iPad Pro guests
`hz120-ipadpro` and `gpuaccel-ipad`. The measuring method is in
`display_refresh_rate.md`.

## Pages

- [Is the GPU in use](gpu_acceleration/device.md)
- [Lag after every boot](gpu_acceleration/shader-cache.md)
- [The shader cache across reboots](gpu_acceleration/shader-cache-reboot.md)
- [The keyed host cache](gpu_acceleration/keyed-cache.md)
- [The keyed host cache: location and rollout](gpu_acceleration/keyed-cache-location.md)
- [Heap textures and index buffers](gpu_acceleration/heaps.md)
- [OpenGL ES](gpu_acceleration/opengl-es.md)
- [Leaf Encoder `endEncoding`](gpu_acceleration/end-encoding.md)
- [Memoryless attachments read before they are written](gpu_acceleration/memoryless-attachments.md)
