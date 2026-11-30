# Secure RTV security model

## Security objective

Secure RTV assumes that model inference code, Python dependencies, model files, image decoders, generated frames, and worker-supplied metadata may be hostile. It is designed so a compromise of the inference process does not normally grant access to the user's home directory, browser data, permanent recordings, application source, model weights, network, or startup files.

It also removes the attack class that motivated this project: there is no localhost browser server, CORS configuration, WebSocket listener, unauthenticated management API, or runtime package/plugin installation endpoint.

## Trusted computing base

The trusted side includes:

- the Secure RTV GUI/controller, sandbox constructor, verifier, and export code;
- Debian's kernel, Bubblewrap, system libraries, Git, FFmpeg, and Python runtime;
- PySide6 and NumPy from exact GUI-environment wheels;
- the NVIDIA kernel and userspace driver boundary;
- the paths the user explicitly selects for input and permanent output.

The Krea backend, backend virtual environment, downloaded weights/configuration, selected image contents, generated data, and worker diagnostics are treated as untrusted or less trusted.

## Runtime namespace

Runtime has no unsandboxed fallback. Before launching the worker, the GUI executes a probe and refuses to continue unless all required checks pass. The worker's first IPC packet must also contain a fresh 32-byte launch token and the sandbox marker.

Bubblewrap creates new user, PID, IPC, network, UTS, mount, and, where available, cgroup namespaces. It drops all Linux capabilities, disables nested user namespaces, requests a new session, and kills the worker when its controller dies.

The worker also applies:

- `PR_SET_NO_NEW_PRIVS=1`;
- `PR_SET_DUMPABLE=0`;
- zero-size core dumps;
- an 8 GiB file-size limit;
- bounded open-file and process limits;
- a restrictive `umask`;
- a Python audit hook that rejects Python-level network operations in addition to the empty network namespace.

## Filesystem exposure

The worker sees only:

### Read-only

- `/opt/secure-rtv`: runtime configuration and sandbox account files only;
- `/opt/krea`: the pinned backend checkout and its backend environment;
- `/models`: downloaded model files;
- `/inputs`: one private session's staged input files;
- required Debian runtime paths and selected system configuration;
- `/sys`, for CUDA/device discovery, read-only.

### Writable and disposable

- `/cache`: per-application-session compiler/model cache;
- `/outputs`: per-application-session recording staging;
- private tmpfs mounts for `/home`, `/tmp`, `/run`, and `/dev/shm`.

The project/build tree is not mounted. The user's real home, `/mnt/c`, browser profiles, SSH agent, D-Bus, Wayland/X11 sockets, permanent recordings, and unrelated files are not mounted. Only discovered `/dev/nvidia*` or `/dev/dxg` device nodes are added to the minimal device filesystem.

## IPC

The GUI and worker communicate only through inherited stdin/stdout pipes. Each packet has:

1. a four-byte big-endian JSON-header length;
2. a JSON object limited to 1 MiB;
3. a declared binary payload limited to 32 MiB.

The worker reserves its original stdout exclusively for protocol packets and redirects ordinary backend output to stderr. The first packet must match a cryptographically random one-launch token. Commands are rejected before authentication.

Preview frames use a fixed contract: exactly 832×480 RGB24, 1,198,080 bytes, with a validated stride. The controller coalesces preview traffic to the newest pending frame and caps non-frame messages at 64, so a compromised worker cannot build an unbounded Qt event backlog. The GUI immediately copies the displayed image away from the IPC buffer. Worker log bursts, lines, GUI log history, protocol fields, and displayed fatal messages are also bounded to reduce memory-amplification attacks.

The token is an IPC-mix-up defense, not a substitute for the namespace. It is removed from the worker environment before third-party modules are imported.

## Input and output files

Selected images are opened without following the final symlink, checked as regular files, limited to 50 MiB, and copied into a random private session directory with exclusive creation. Image decoding occurs only inside the worker. Pillow's decompression-bomb limit is set to 50 million pixels.

The worker cannot see the permanent recordings directory. It writes a staged MP4 through a bounded FFmpeg queue. Export then:

- accepts only a simple `.mp4` basename;
- opens source and destination through directory file descriptors;
- uses `O_NOFOLLOW`, `O_NONBLOCK`, and regular-file `fstat` checks;
- enforces an 8 GiB maximum and destination-space headroom;
- creates the destination with `O_EXCL` and never overwrites an existing file;
- removes a partial destination after failure.

If export fails, the GUI preserves the random recovery session rather than deleting the staged file.

## Installation and supply-chain controls

The native GUI environment contains only exact, SHA-256-locked binary wheels plus a locally built, reproducible pure-Python Secure RTV wheel. Installation uses `--require-hashes`, binary-only mode, and no remote build backend for the trusted GUI. A separate full-release manifest hashes every required source, script, configuration, documentation, requirement file, and bundled wheel so incomplete or modified copies fail before installation.

The build-only `uv` wheel is exact and SHA-256 locked. The Krea source checkout is pinned to full Git commit `acf4b7b4e1a3049a0e04782e751d12203334038d`. Backend dependencies and model downloads execute in a Bubblewrap build namespace with a private home and no access to the user's ordinary home or Windows mounts. Network is available only because those artifacts must be fetched.

The backend environment is intentionally treated as untrusted at runtime. PyTorch is installed from the CUDA 12.8 index as binary wheels. The upstream backend source is read-only during package installation except for its separate `.venv` mount.

The model downloader pins repository revisions and verifies published SHA-256 digests for the 28.6 GB Krea checkpoint and three large Wan files. Smaller Wan repository files are protected by the pinned repository revision but are not all independently listed in the release hash file; they remain untrusted data inside the runtime sandbox.

The GUI checks the backend Git commit, rejects tracked modifications, and rejects unexpected untracked files in the executable source tree before every real-model launch.

## What a worker compromise can still do

A successful compromise inside the worker can normally:

- read the backend environment, model weights, selected input image, and system runtime files exposed to it;
- corrupt the current disposable cache and staged recording;
- send deceptive frames, logs, status, or an inert malicious `.mp4` payload for the user to save;
- consume CPU, RAM, GPU memory, disk quota within the staging limit, and GPU time;
- exercise the Linux kernel and NVIDIA driver interfaces required for CUDA.

It should not normally be able to:

- access the network;
- read or modify ordinary home-directory files or Windows drives;
- change application/backend code, virtual environments, configuration, or model weights;
- alter prior permanent recordings;
- modify shell startup files, browser profiles, SSH keys, or desktop autostart entries;
- persist through the per-session cache after it is deleted.

## Residual risks

No userspace sandbox can guarantee that “nothing on the computer can be touched.” A kernel, Bubblewrap, FFmpeg, Python, Qt, or NVIDIA-driver vulnerability could permit escape. The trusted GUI or installer may contain defects. A hostile worker can attempt denial of service, and a specially crafted exported file could target software used later to open it.

For stronger separation from kernel or driver compromise, use a dedicated physical machine or a VM with GPU passthrough and no sensitive host mounts. Secure RTV does not claim that level of isolation.

This prototype has not undergone an independent security audit. Use [GitHub's private vulnerability reporting form](https://github.com/DKremelberg/Secure-RTV/security/advisories/new) to report suspected vulnerabilities privately and do not include credentials, private prompts, or personal images in reports.
