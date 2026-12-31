<p align="center">
  <img src="Podly.png" alt="Podly app icon" width="128">
</p>

<h1 align="center">Podly</h1>

<p align="center">
  A simple macOS music downloader and library manager for your iPod collection.
</p>

Podly helps you find and download music, organize your local files, and edit track
metadata, lyrics, and artwork. Downloads are saved to a folder you choose.

## Features

- Search by song and artist, or paste a supported Spotify, YouTube, or SoundCloud link.
- Download with spotDL or yt-dlp, with automatic fallback where applicable.
- Browse and play your downloaded music.
- Edit tags, lyrics, and cover artwork.
- View library statistics, including track count, storage, duration, formats, artists, albums, and genres.
- Use Podly in English, Thai, Korean, or Japanese.

## Requirements

- macOS 13 or later.
- Python 3, spotDL, yt-dlp, FFmpeg, and mutagen.
- Xcode Command Line Tools are needed only to build Podly from source.

Install the required tools:

```bash
python3 -m pip install spotdl mutagen
brew install yt-dlp ffmpeg
```

## Build and run

Clone the repository and build the app:

```bash
git clone https://github.com/monysp/podly.git
cd podly
./build.command
```

The app is created at `build/Podly.app`. The build script opens it when the build completes.

## Quick start

1. Open **Settings → Tools** and check that the required tools are available.
2. On **Home**, choose a download folder, then search for music or paste a supported link.
3. Open **Library** to play tracks, edit metadata, and manage your downloaded files.
4. Open **Statistics** to see an overview of your local music library.

## Using downloaded music with an iPod

Podly saves music to your chosen folder. It does not currently transfer tracks to Apple Music
or sync an iPod automatically. To use downloaded files with an iPod, import them into the
Music app, then sync your iPod through Finder.

## Notes

- SoundCloud downloads depend on whether the track is accessible through the supported tools.
- Podly is not affiliated with Spotify, spotDL, yt-dlp, or Apple.
- Only download content you have permission to access and save. Follow applicable service
  terms and copyright laws.

## License

MIT License. See [LICENSE](LICENSE).
