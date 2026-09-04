## V3.1 build fix

- Fixed Xcode/ARC rejection when reading deferred Objective-C class pointers.
- `__dg_nlclslist` is now read as raw `uintptr_t` words and bridged to `Class` entry-by-entry.
- No change to the OFF/OFF runtime design from V3.

# DualGram Manager — Choco-style V3

Feather build for three separate dylibs:

- `DualGramManager.dylib`
- `Beegram.dylib`
- `RyukGram.dylib`

## V3 OFF/OFF crash fix

The original managed build deferred C/C++ startup sections, but RyukGram also contains an Objective-C non-lazy class list (`__objc_nlclslist`). iOS invokes `+load` from that list as soon as Feather maps the dylib, even when the manager switch is OFF. That creates a partially-started tweak and can crash Instagram during login.

V3 renames that section in the managed RyukGram output and the manager replays its `+load` methods only when RyukGram is enabled. Beegram has no non-lazy Objective-C class list in the supplied binary.

Expected states after reopening Instagram:

- Beegram OFF + RyukGram OFF: neither tweak startup path runs.
- Beegram ON + RyukGram OFF: Beegram only.
- Beegram OFF + RyukGram ON: RyukGram only.
- Beegram ON + RyukGram ON: both.

Open the panel by touching the screen with three fingers at the same time. Changes apply after closing/reopening Instagram.
