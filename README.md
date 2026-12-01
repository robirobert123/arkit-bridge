# ARKit Bridge

Stream an iPhone's ARKit body tracking, LiDAR depth, person segmentation and camera image to your computer over a USB cable, as a plain WebSocket. Any language with a WebSocket client can read it, including a web page.

Built for iPhones with LiDAR (Pro models). No third-party code in the app: only Apple frameworks (ARKit, Network, Core Image, SwiftUI).

## What you get, per camera frame

1. A JSON text message:
   ```json
   {"type":"frame","t":1234.56,"image":[1920,1440],"intrinsics":[…9],"cameraTransform":[…16],"tracking":"normal",
    "body":{"tracked":true,"scale":1.0,"root":[…16],"joints":[[x,y,z,u,v,tracked], …91]}}
   ```
   - `joints`: the 91 joints of `ARSkeletonDefinition.defaultBody3D` (names in the `hello` message). `x,y,z` in meters in camera space (x right, y up, −z forward, landscape sensor orientation); `u,v` in pixels of the full-resolution camera image; `tracked` 1 or 0.
   - Matrices are column-major.
2. Binary messages with a 20-byte little-endian header: `kind u8`, 3 reserved bytes, `width u32`, `height u32`, `timestamp f64`, then the payload:
   - `kind 1`: JPEG color image (at most 960 px wide, landscape).
   - `kind 2`: LiDAR depth, `uint16` millimeters, 0 = no data (256×192).
   - `kind 3`: person segmentation, one byte per pixel, 0 = background, 255 = person.

### Modes

ARKit cannot give the 3D skeleton and LiDAR depth at the same time on current iPhones, so the app has two modes (switch in the app, or send the text message `{"type":"mode","mode":"lidar"}` / `"body"`; a new `hello` follows):
- `body` (default): 3D skeleton (`body`), camera image.
- `lidar`: LiDAR depth (`kind 2`, smoothed when available, 256×192) and person segmentation (`kind 3`, 256×192), ~60/s each on an iPhone 16 Pro Max. ARKit does not accept body detection together with person segmentation, so there `body2D` is not sent; on devices that accept both it is `"body2D":{"joints":[[u,v,tracked], …]}` in pixels of the full-resolution image (`[-1,-1,0]` for joints ARKit cannot see), names in `jointNames2D`. Use your own 2D pose model (e.g. MediaPipe) and read each joint's depth from `kind 2`.

The `hello` lists the active `mode` and the `semantics` the device accepted.

On connect, the app first sends `{"type":"hello","protocol":1,"jointNames":[…],"semantics":[…]}`. Frames are dropped rather than queued if the computer reads too slowly, so latency stays low.

## Privacy

The server listens on the phone's loopback interface only (`127.0.0.1:8765`), so it is reachable through the USB cable and not from Wi-Fi. Nothing is sent anywhere else.

## Build

GitHub Actions builds an unsigned `ArkitBridge-unsigned.ipa` on every push (see `.github/workflows/build.yml`); download it from the run's artifacts. Locally on a Mac: open `ArkitBridge.xcodeproj` in Xcode 16+.

## Install from a Mac

Sign in once in Xcode (Settings → Accounts → + → Apple ID; a free account works), plug in the iPhone, then run `./mac/install.sh`. It builds, signs with your Personal Team, installs and launches the app. Free accounts: re-run it every 7 days.

## Install without a Mac

Sign the `.ipa` with your own Apple account using an open-source sideloader, for example [Impactor](https://github.com/claration/impactor) (`plumesign`), which runs on Linux, Windows and macOS. With a free account the app must be re-signed every 7 days. Use a dedicated Apple account for this.

## Use

```sh
iproxy 8765 8765          # from libusbmuxd-tools; forwards localhost:8765 to the phone over USB
```
Open the app, point the back camera at a person, then open `examples/viewer.html` in a browser (serve it from `localhost`).

## License

MIT, see `LICENSE`.
