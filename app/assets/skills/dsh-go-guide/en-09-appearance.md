# Appearance

Adjust light and dark, colors, icons, the launch screen, wallpaper, theme packs and chat text size. The app icon updates when you return to the home screen; other changes apply right away.

## Theme

<!-- nav: commonSettings,pluginsTheme -->
`Settings › Theme` · [Open](dshgo://open/appearance)

- **Light and dark**: **Light**, **Dark** or **System** (default).
- **Colors**: Mist, Teal, Dusk, Aqua, Amber, Slate, or **Custom** to drag the hue bar or pick a suggested color. On Android 12 and later, **Use wallpaper colors** follows your wallpaper. You can paste a six-digit color such as `#5D3D21` under Custom. Text and controls still adapt to light and dark modes for contrast. If `ui.json` sets the color, tap its source badge to restore manual selection.
- **Feature icons**: tile style in All features and elsewhere: Duotone, Geometric or Glass.
- **App icon**: Mist blue, Nightfall, Frost white or Ink. When done, you'll see **Icon selected. Return to your home screen to see the change.** On Android and HarmonyOS (not iOS), **Picture shortcut** adds a separate home-screen shortcut with your own photo: pick a picture, drag or pinch to fit, name it, tap **Add to home screen** and confirm.
- Select **Use current app icon**, enter a name in your preferred language and tap **Add to home screen** to create a separate shortcut without choosing a picture. The original app keeps its name. Voice support for shortcut names depends on your phone’s assistant.
- Conversation shortcuts (Android only). Long-press a conversation in the list and choose **Add a picture shortcut to the home screen**. Choose **Use current app icon** or crop a picture, check the name and tap **Add to home screen**. Tap the shortcut to open that conversation on its original host. Adding the same conversation again updates the existing shortcut. The picture stays on your device.
- **Launch screen**: **Default** or **Custom**. Turn off **Play on startup** to open the app directly next time. Your chosen media stays available for previews. On desktop, the app opens directly by default. You can choose a PNG, JPEG, WebP or GIF up to 8 MB. On mobile, the default is an approximately 4-second whale animation (still icon with reduced motion). Mobile also supports custom pictures and animations up to 8 MB or videos up to 30 MB. A custom launch screen plays once on a cold start. Click or tap to skip. Set **Fit** (**Reposition** when set to **Fill**) and **Background**, tap **Preview**, and toggle **Play sound** for videos with audio (quiet when muted or on vibrate).
- **Wallpaper**: **Default** or **Custom**, shown on home, in chats and in the drawer. Supports pictures (PNG, JPEG, WebP, GIF, up to 25 MB) or MP4 videos (up to 30 MB, unavailable on desktop and HarmonyOS), with **Reposition**, **Blur**, and separate **Lighten** (light mode) and **Dim** (dark mode) levels; cards, inline code and table headers soften automatically to blend with custom wallpapers. Videos loop muted by default (adjust with **Video sound**), pause in the background, and show only the first frame when **Play video** is off or reduced motion / Lightweight mode is active. Switching back to **Default** keeps your saved wallpaper.
  - If your wallpaper looks too dark, drag **Dim** to the left in dark mode. Light and dark modes remember separate levels. If you see an overlay on a photo, turn off **Keep text readable** and check that you can read the chat.
- Under **Assistant reply style**, choose **Plain**, **Card** or **Side rule** for the default theme. This changes the reply text layout and keeps your palette. Theme packs use their own styles. Returning to the default theme restores your choice.

## Theme packs and Theme Studio

For a solid look without borders, choose “Flat” in Theme Studio and set “Edge width” in materials and “Border width” in shapes to zero. Adjust “Edge highlight” separately. Save and apply the theme to update cards, bubbles and glass surfaces.

In [Theme settings](dshgo://open/appearance), tap “Create Custom Theme Pack”, expand “Fonts” and tap “Pick a font file” to import a local TTF or OTF. Replies and headings preview the new font. Tap **Also use this font for the interface and Tavern** to use it there too. Code and character cards with their own font keep their settings. “Save & Apply Theme Pack” stores a copy in the app. Chat text size remains independent.

Each theme can contain up to 32 MiB of fonts and images combined. Reusing a font file counts it only once. Exporting the theme includes its font files. For compatibility with older app or Workshop versions, keep each font at or below 16 MiB.

At the bottom of Theme settings under "Theme Packs & Workshop", switch between built-in presets, import or export `.zip` theme packs, or open Theme Studio to build your own:

- Customize backdrop gradients and patterns, elevated surfaces, gradient user bubbles, glass assistant cards, fade dividers and max bubble width, with undo, templates, randomizer and harmonize tools.
- In Theme Studio, open more options under Components. Pick a PNG, WebP or GIF for the assistant, then use **Assistant avatar size** to adjust it from 16 to 64 dp (default 24 dp). The same control appears below the active theme pack when it includes an assistant avatar. The size applies immediately to all themes on this device and stays out of exported packs.
- Open **Workshop** to browse, **Preview theme** (supports **Try across the app**, automatically restoring without saving settings or temporary files when you close or tap **Exit preview**, or tap **Install now**) and install community theme packs, or upload your own; see [Pets and Workshop](06-pets.md#workshop).

## Reading chats

In the Appearance group on the Settings page:

- **Chat text size**: Enter a number from 8 to 32 (for example, 12.5), check the preview and tap **Save**. The former **Small** setting was 14.4. Tap **Restore default** and save to return to 16. Chat text still follows system font scaling. The header and message box are unchanged.
- On desktop, turn on **Fit chat width to window** to let native messages and the input box fill the space between the sidebars. Turn it off to restore the default 720 dp reading column.
- **Collapse steps when done**: on by default. When a reply finishes, thinking and tool calls fold into one line; tap to expand. While thinking, the block stays fixed-height showing the latest three lines; tap to expand or fold back.
- **Steps to keep visible while generating** applies to native chats with folding enabled. By default, the latest 7 completed steps stay visible and earlier ones fold into one row. Enter 0 to keep only active steps and the answer. Pending approvals and interactive cards stay visible.
- Turn off **Collapse steps when done** to reveal **Expand reasoning and tool details**. Native chats can then show reasoning as plain text and expand text-based tool output. Tap a heading to collapse it. Image groups keep their thumbnails. Translation stays manual.
- **Jump to the start of long replies** is off by default. In a native chat, turn it on to see the first visible reply of a completed turn when following along at the bottom. Scroll up during a reply to keep your place. Reopening a chat does not trigger a jump.
- **Pets**: see [Pets and Workshop](06-pets.md); for Companion room appearance, see [Companion room, Porch and Whale Island](19-companion.md).
