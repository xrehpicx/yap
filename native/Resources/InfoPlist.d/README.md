# Info.plist fragments

`scripts/build-native.mjs` writes the base `Info.plist` and then merges every `*.plist` in this
folder into it, by name. A feature that needs a key of its own adds a file here and leaves the
script alone.

- Each file is a property list with a dictionary at its top. Check it with `plutil -lint`.
- A top-level key belongs to one file. The build stops when two files, or a file and the base, have
  the same key.
- File names use letters, digits, `.`, `_` and `-`.

Try a merge without building: `node scripts/plist-fragments.mjs copy-of-Info.plist`.
