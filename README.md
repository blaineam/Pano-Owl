<p align="center">
  <a href="https://wemiller.com/apps/pano-owl/"><img src="docs/readme/icon.png" width="128" height="128" alt="Pano Owl's app icon"></a>
</p>

<h1 align="center">Pano Owl</h1>

<p align="center"><b>Stitch any panorama, in 360.</b></p>

<p align="center">
  <a href="https://apps.apple.com/app/id1560273409"><img src="docs/readme/app-store.png" height="44" alt="Get Pano Owl on the App Store"></a>&nbsp;
  <a href="https://wemiller.com/apps/pano-owl/"><img src="docs/readme/website.png" height="44" alt="See more on the website"></a>
</p>

<p align="center">
  <img src="docs/readme/hero.webp" width="100%" alt="Pano Owl on three iPhones and an iPad: guided capture aiming at a dot between tall trees, a panorama in the 360 viewer, the stitching options, and a library of panoramas">
</p>

An owl can turn its head most of the way around. You can't, so here's an app for that. Pano Owl helps you photograph everything around you, stitches the pictures into one big panorama, and then lets you step back inside it.

It works on iPhone and iPad, from a quick two-photo sweep to a full 360 with a billion pixels. All of the stitching happens on your device.

## What the owl can do

- **Aims for you.** Point at the dot, and Pano Owl takes the picture by itself. If you move too much, it throws that frame away and lets you try again.
- **Stitches nearly anything.** Photos, frames from a video, a mixed pile of several panoramas, or a slow slide along a wall. Choose flat, cylindrical or a full sphere.
- **Handles tricky scenes.** It blends bright and dark exposures into one, and keeps people who walk past from turning into ghosts.
- **Keeps the detail.** Huge panoramas are built piece by piece, so your device's memory doesn't set the size.
- **Tidies up.** Straighten the horizon, drag the corners, or let auto-crop find the largest clean rectangle.
- **Lets you look around.** Drag or move your device to explore a finished 360. Photos, web viewers and Apple Vision Pro recognize it as one too.

## Get it

[Pano Owl is on the App Store](https://apps.apple.com/app/id1560273409) for iPhone and iPad, with iOS or iPadOS 26 or later. You buy it once, and everything is included.

## Build it yourself

You need a Mac with Apple silicon, a current version of Xcode, and a cup of coffee: the first build makes its own small copy of OpenCV, which takes about 20 minutes. You only do that once.

```sh
brew install xcodegen cmake ninja
git clone https://github.com/blaineam/pano-owl.git
cd pano-owl
./CVPrebuilt/build-opencv-xcframework.sh
xcodegen generate
open PanoOwl.xcodeproj
```

Choose the PanoOwl scheme and your own team under Signing, then press Run.

Wondering how it fits a gigapixel into a phone? [How Pano Owl works](docs/HOW-IT-WORKS.md) shows you around.

## Lend a wing

Bugs, ideas and pull requests are all welcome. [Open an issue](https://github.com/blaineam/pano-owl/issues), or read [how to contribute](CONTRIBUTING.md) first. We keep things friendly here, and the [code of conduct](CODE_OF_CONDUCT.md) says how. For a security problem, please use **Report a vulnerability** on the Security tab.

## License

Pano Owl's code is free software under the [GNU AGPL, version 3 or later](LICENSE). Read it, learn from it, change it and share it, as long as you pass the same freedoms on.

The name, icon and artwork stay with Pano Owl, and [TRADEMARKS.md](TRADEMARKS.md) explains what that means for a fork. Parts made by other people keep [their own licenses](THIRD-PARTY-NOTICES.md).

<p align="center"><sub>Made by <a href="https://wemiller.com">Blaine Miller</a>, along with <a href="https://wemiller.com/apps/">a whole family of apps</a>.</sub></p>
