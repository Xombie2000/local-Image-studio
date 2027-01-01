# Changelog

## 2.0.0-preview.2

Local Image Studio 2.0.0 Preview 2 moves the application backend to Swift. You can open and browse your library without starting a Python application server.

- **Japanese prompts in Krea.** The app translates Japanese into English before generation, even with Enhance off. History keeps the original prompt and the text sent to Krea. When oMLX is selected, the app checks it and starts it if needed.
- **Images and projects.** Swift manages SQLite migrations, project edits, lossless archive and restore, job progress, and result storage. File moves handle name collisions and roll back if a database update fails.
- **Video.** Generate local LTX-2.5 clips from text or a still image, import copies, play and export clips, or upscale 2× with FFmpeg Lanczos. SeedVR2 supports still images only.

- Discover prompt-helper models from both LM Studio and oMLX, label them by provider, and route each request to the selected local server.
- Make project selection reveal its filtered image history and show a clear empty-project state.
- Permanently remove a project's local images, thumbnails, metadata, and package when the project is deleted.

## 2.0.0-preview.1

- Replaced the web wrapper with a native SwiftUI workspace.
- Added local model selection for FLUX.2 Klein 4B, FLUX.2 Klein 9B, and Krea 2 Turbo.
- Added SeedVR2 upscaling, project packages, image history, variants, and reference editing.
- Made prompt enhancement explicit, reversible, and failure-safe.
- Added local-only backend lifecycle management and model-memory retention controls.
- Added a native English/Japanese interface that follows the macOS app language.

This preview targets Apple Silicon and expects an existing compatible MFLUX installation and local model cache. It is ad-hoc signed and not notarized.
