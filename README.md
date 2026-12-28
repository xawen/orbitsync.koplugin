# Orbit Sync for KOReader

A small KOReader plugin that adds two one-tap [BookOrbit](https://github.com/bookorbit/bookorbit) actions, for use in Bookshelf's start menu, a gesture or a profile:

- **BookOrbit: sync now** refreshes the OrbitShelf shelves and runs BookOrbit's full library sync.
- **BookOrbit: sync + download new books** first downloads the books this device doesn't have, then does the same sync.

Both turn Wi-Fi on if it is off.

> **Status:** tested in simulation only. Not yet confirmed on an e-reader.

## Requirements

- KOReader
- The official BookOrbit plugin, signed in
- OrbitShelf and Bookshelf
- BookOrbit 3.10 or newer, for the download action

## Install

1. Download `orbitsync.koplugin.zip` from the [latest release](https://github.com/xawen/orbitsync.koplugin/releases/latest), unzip it, and copy the `orbitsync.koplugin` folder into KOReader's `plugins` folder. The result should be `plugins/orbitsync.koplugin/main.lua`, with no doubled folder.
2. Fully exit and restart KOReader.
3. Pick the action under **System action > General**, near the end of the list.

To remove it, delete the folder and restart KOReader.

## Before you download

- The download action uses the folder and format set in the BookOrbit plugin. Keep **Files already there** on **Skip existing**.
- It covers every library your BookOrbit account can access. There is no library filter yet.
- It asks first only when more than 25 books are missing. Smaller batches start straight away.
- A book deleted only from the device counts as missing and downloads again.
- Books on the device that BookOrbit hasn't matched also count as missing, so downloading can create duplicates.

## Compatibility

Orbit Sync changes no files of the other plugins, but it relies on their internals. If an update changes those, it is designed to show a message instead of crashing.
