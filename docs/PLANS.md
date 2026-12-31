# Free tier and Pano Owl Pro

From 2.7.0 Pano Owl is free to download.

| | Free | Pro |
|---|---|---|
| Capture, stitch, preview, adjust, 360 view, HDR fuse, library | yes | yes |
| Panoramas to keep | one per calendar month | unlimited |
| Export size | up to 100 MP | whatever the photos support |

**Pro** comes from any of: `com.blainemiller.OwlPano.pro.monthly`, `.pro.yearly`, `.lifetime`; a Miller
Suite or Ultimate plan bought in any app; or having bought Pano Owl before it was free.

## Rules

- Only **keeping** counts. Trying, failing, aborting, a poor result or pressing New costs nothing.
  "Keep This Panorama" stands where Save and Share go, and says what it will use.
- The kept set can be re-projected, adjusted, redone and saved again until the month ends, also after
  a relaunch. It is recognised by its files (`PanoSetID`), in any order.
- Once it's used, a different set stops **before** the engine runs. Its frames are kept, and a plan
  bought there carries on with them.
- It comes back at midnight on the 1st, on the device's own calendar. The count is per device.
- One run that finds several panoramas counts once. An HDR fuse is one photo and doesn't count.
- Shortcuts: checked before stitching, counted when the file is handed over. A paused job always finishes.
- The size limit is applied in the engine (`StitchOptions.maxOutputPixels`), after auto-crop, with the
  framing unchanged. `PanoResult.fullPixelWidth/Height` is what it would have been.
- Why 100 MP: iPhone's own Panorama goes up to 63 MP, so free still beats it.

## Where it lives

`Suite/PanoPlan.swift` rules, no StoreKit · `Suite/PanoSuite.swift` who has paid ·
`Suite/PanoPlansView.swift` notices, and the plans screen's store · `Suite/PaywallContent.swift` what the plans
screen shows (pictures in `Resources/Pano Owl paywall.xcassets` and `Bundle icons.xcassets`) ·
`Packages/MillerSuite` shared purchase code and the screen itself (copied by `Scripts/sync-miller-suite.sh`, don't edit).

`PanoOwl/Resources/Suite/MillerSuiteRegistry.json` (which apps the Suite covers) is private and
git-ignored. Without it the app builds and plans bought in Pano Owl work, but a Suite plan bought in another app
unlocks nothing and the bundle pictures show only Pano Owl's icon. Don't submit such a build.

## The plans screen

The shared `SuiteShowcaseView`. Everything the app sells is on it, with the App Store's own prices:

| Purchase | Product id (`com.blainemiller.OwlPano.…`) |
|---|---|
| Pano Owl Pro | `pro.monthly`, `pro.yearly` (selected at first), `lifetime` |
| Miller Suite | `suite.suite.monthly`, `suite.suite.yearly` |
| Ultimate | `suite.ultimate.monthly`, `suite.ultimate.yearly`, `suite.ultimate.lifetime` |

`PanoOwned` decides what is still for sale. Earlier buyers and lifetime owners see only the bundles, a Suite
member sees only Ultimate, and with Ultimate the button in About goes away.

A debug build opens the screen on one purchase with `-UITestMode YES -UITestScenario free -PanoOwlPlans <product id>`
(listed prices, nothing can be bought). `PlansUITests/testReviewPictureOfEveryPurchase` makes one App Review picture
for each purchase that way.

## Sharing with the other apps

`MillerSuiteIdentifier` in both Info.plists names the shared keychain groups and the iCloud container; the
entitlements list them. `MillerSuiteCloudKit` is only in the iPhone and iPad Info.plist. The Mac UI-test host has neither
iCloud nor keychain groups and shares nothing.

## Release day, in this order

1. In App Store Connect, check that every build ever sold is numbered **below 150** and this release is
   **150 or higher**. If not, change `firstFreeBuild` in `PanoSuiteConfig.earlierBuyers`.
2. Drop the price to free. Set `freeSince` no later than that moment (2026-12-28 is fine for any later day).
3. Release 2.7.0 right after. Anyone who downloads an older build in between gets everything for good.

Releasing before the price drops would lock out people who had just paid.
