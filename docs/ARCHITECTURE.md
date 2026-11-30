# Architecture

## Components

### Native GUI

`secure_rtv.app` is a PySide6 desktop process. It owns user interaction, input selection, permanent export, preview rendering, and the worker lifecycle. It never imports Krea or PyTorch.

### Controller

`secure_rtv.controller` launches Bubblewrap through a narrowly controlled `subprocess.Popen` child, supplies a fresh handshake token, frames commands, validates the worker's first response, parses fixed-size preview frames, bounds diagnostics, and terminates protocol violators.

### Sandbox planner and verifier

`secure_rtv.sandbox` constructs an explicit allowlist of mounts, devices, environment variables, and namespaces. `secure_rtv.verify` launches a separate probe that checks hidden home/Windows paths, no network, read-only mounts, private home, and writable staging before the model is allowed to start.

### Worker

`secure_rtv.worker` is the only process that imports third-party inference code. It applies process hardening before those imports, reads commands, validates all fields, produces a fixed RGB24 stream, and controls recording. It does not listen on a socket.

### Krea adapter

`secure_rtv.backend_krea` imports the pinned `release_server.py` module as a library but never starts Uvicorn or FastAPI. It uses upstream `GenerationSession`, `GenerateParams.start_frame`, block generation, and prompt-embedding interpolation directly.

### Recorder and secure export

`secure_rtv.recorder` pipes raw frames to Debian FFmpeg through a bounded queue. It can write only to `/outputs` in the sandbox. `secure_rtv.paths.export_recording` later copies a validated regular file into a user-selected host directory without following symlinks or overwriting files.

## Data flow

```text
prompt/settings ───────────────┐
selected image ── secure copy ─┼─> read-only /inputs
                               │
Qt GUI -> authenticated pipe -> Bubblewrap worker -> Krea GenerationSession
  ^                                   │                   │
  │                                   │                   └─ CUDA/NVIDIA
  └──── fixed RGB24 frame packets ────┤
                                      └─ raw frames -> FFmpeg -> /outputs

/outputs/staged.mp4 -> trusted secure copy -> permanent recordings directory
```

## Generation lifecycle

1. The GUI creates a random 0700 session with `inputs`, `outputs`, and `cache` subdirectories.
2. It verifies the pinned backend checkout and executes the namespace probe.
3. It creates a 32-byte random token and starts Bubblewrap with cleared environment and explicit mounts.
4. The worker hardens itself, removes the token from its environment, sends an authenticated hello, and loads the model.
5. A `start` command creates an upstream `GenerationSession` for text or a staged start image.
6. One upstream block is generated at a time. Commands are processed between blocks, allowing stop, recording changes, and prompt interpolation.
7. Decoded frames are validated, optionally recorded, and sent as fixed raw RGB packets.
8. At completion, the session is disposed and the worker returns to ready state without reloading model weights.
9. When the app exits, Bubblewrap dies with its parent and the ordinary session directory is deleted.

## Why no localhost server

A native process pipe is not addressable by arbitrary webpages, other users on the LAN, or unrelated local applications. Removing HTTP also removes CORS, host-header, DNS-rebinding, route-authentication, cookie, WebSocket, and port-binding concerns. The random handshake catches accidental or malicious process/pipe substitution, while Bubblewrap limits consequences if the actual model process is compromised.

## Deliberate omissions

Version 0.1.29 has no runtime package installation, model plugins, arbitrary Python nodes, shell commands, remote API, cloud account, telemetry, URL input, file-browser endpoint, arbitrary output path from the worker, or persistent worker-writable cache. These are exclusions, not missing security patches.


## 0.1.29 streaming extensions

The 0.1.29 baseline retains the original trusted-GUI/untrusted-worker boundary while adding continuous generation, MP4 metadata, paced preview, live prompt interpolation, explicit `Switch Scene Now`, and Krea `keep_first_frame` soft identity locking. Automatic hard temporal refresh is disabled in the known-good configuration because it caused visible scene restarts. None of these extensions grants the worker network access or access to the permanent recording directory.
