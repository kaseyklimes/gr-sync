# GR Sync

GR Sync is an iPhone app that copies JPEGs from a Ricoh GR camera to Photos. Tap Connect and it wakes the camera over Bluetooth, joins its Wi-Fi and shows what's on the card. Pick photos, or sync everything that isn't on the phone yet.

- It copies the camera's original full-size JPEGs. RAW files and movies are ignored.
- It skips photos it has already copied, and photos already in your library.
- It keeps copying when you leave the app, and picks up where it left off if it's stopped.
- It switches the camera's Wi-Fi off when you disconnect, or after three minutes untouched.
- It has no account, server or analytics. The app talks only to your camera.

## Why not use Ricoh's app?

I built this because I really don't like using Ricoh's app, [GR WORLD](https://www.ricoh-imaging.co.jp/english/products/app/gr-world/), to get photos from my GR onto my iPhone. I wanted something simpler that copies just the JPEGs straight into Photos, without duplicates.

GR WORLD does more than this app. It can fire the shutter remotely and add your phone's location to photos, and it supports the GR II and GR IV. If you need any of that, use it instead.

## What it has been tested with

One camera, a GR IIIx, and one iPhone, an 18 Pro. A GR III probably works, because other projects document the same Bluetooth and Wi-Fi interfaces for it. The GR IV and GR II are untested. If you try another model, please open an issue and say how it went.

Check that your photos have arrived before you format a card.

## Building it

You need:

- a Mac with Xcode 26 or later, and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`)
- an iPhone on iOS 26 or later
- a paid Apple Developer Program membership, because Apple doesn't offer the Hotspot capability, which lets the app join the camera's Wi-Fi, to free accounts

1. Create `Local.xcconfig` in this folder. Git ignores it.

   ```
   APP_ID = com.yourname.grsync
   DEVELOPMENT_TEAM = YOURTEAMID
   DEVICE = your iPhone's identifier, from `xcrun devicectl list devices`
   ```

2. Sign in to your Apple account in Xcode › Settings › Accounts.
3. Plug in the iPhone, unlock it and run `./phone.sh`.

To work in Xcode instead, run `xcodegen generate` and open `GRSync.xcodeproj`.

**With a free account (untested):** delete the `entitlements` block from `project.yml`, and switch on the camera's Wi-Fi and join it by hand before tapping Connect. The app looks for a camera on the current network before it tries Bluetooth.

## First use

1. On the camera, go to MENU › Wireless Connection › Bluetooth Setting and set Action Mode to On anytime.
2. In the same menu, choose Pairing › Execute Pairing.
3. In GR Sync, tap Connect and type the code the camera shows.
4. Allow Bluetooth, Photos, Local Network and joining the camera's Wi-Fi. Choose full access to Photos, or the app can't tell which photos you already have.

Unplug the camera from USB first. It won't turn on its Wi-Fi while plugged in.

If a sync goes wrong, ⋯ › Copy last sync log gives a timed account of what happened. It includes your camera's Bluetooth and Wi-Fi names, but not the password.

## Working on it without a camera

`tools/fake_camera.py` serves a folder of JPEGs the way the camera does:

```
python3 tools/fake_camera.py <folder of .JPG files> 8765
```

Run the app in the simulator with the launch argument `-cameraHost 127.0.0.1:8765`. The UI test in `GRSyncUITests` uses the same setup and expects files named `R0000219.JPG` to `R0000224.JPG`. Bluetooth, joining Wi-Fi and background copying need a real iPhone.

## Credits

The Bluetooth identifiers come from [ricoh-gr-bluetooth-api](https://github.com/dm-zharov/ricoh-gr-bluetooth-api). [GRsync](https://github.com/clyang/GRsync) and other projects worked out the Wi-Fi interface.

This project isn't affiliated with or endorsed by Ricoh. RICOH and GR are Ricoh's trademarks.

## License

[MIT](LICENSE)
