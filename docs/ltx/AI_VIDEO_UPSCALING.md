# AI video upscaling assessment

Status: not enabled. No models or dependencies were downloaded or changed.

The installed MFLUX 0.19.1 SeedVR2 entry point is `mflux/models/seedvr2/variants/upscale/seedvr2.py`. Its public method is `generate_image(image_path, resolution, softness, seed) -> GeneratedImage`. It preprocesses a still image, creates single-image noise/conditioning, decodes it, and applies image color correction. The existing app invokes precisely this still-image path. Temporal kernels inside the model do not establish a supported temporally coordinated MP4 workflow.

Frame-by-frame use would provide no demonstrated temporal correspondence, motion handling, or flicker control. Independent noise, restoration detail and color correction can change between frames. It is unsuitable to advertise as validated AI video upscaling. The local 512×512 → 1024×1024 still-image test completed in 33.94 seconds wall time (31.54 seconds reported inference time; 25.75 GB reported peak memory). That is a single-image measurement, not a video speed or memory benchmark, and cannot establish temporal quality.

The installed LTX spatial x2 upscaler is used by the distilled two-stage generator's `_upsample_latent` path. It operates on LTX latents between denoising stages; it is not an arbitrary decoded-MP4 enhancement API. Repurposing it would require a verified encode/upscale/refine/decode pipeline and a quality study. Merely passing an MP4 through the weight file is not a supported operation.

Before enabling an AI path, a future evaluation should use static textures, fast motion, occlusion, faces, fine lettering, and scene changes; compare detail retention, motion-aligned temporal error and visible flicker against the source and Lanczos baseline; measure end-to-end time, actual memory pressure and swap on the 64 GB machine; and test cancellation and audio synchronization. An implementation supporting adjacent frames must first be identified in the existing runtime, or separately approved dependencies/models would be needed. No unvalidated AI option is exposed now.

The shipped video upscale action is explicitly **FFmpeg Lanczos 2× (non-AI)**. It creates a new H.264/AAC MP4 with preserved frame timing, a thumbnail, processing time and parent lineage. Its deterministic spatial filter does not add generative texture, and does not establish new visual detail. Full decode was verified for the short test output.
