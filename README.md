# Score Ribbon

Score Ribbon is a local macOS editor for performance videos with a timed sheet-music strip. It exports H.264 MP4, keeps compatible AAC audio as-is, and uses the original aspect ratio. Each project stores the PDF crop, start time and playhead cues for every strip.

## Make a performance video

1. Open **Score Ribbon.app**. Choose a recording and a score PDF. macOS may ask for permission to read files from the folder you selected.
2. Seek to the start of a score system. Drag a rectangle around the notation to add it at that time.
3. Seek to a note or bar, then click its horizontal position inside the selected strip. Repeat where the tempo changes. The playhead interpolates between cues. A new strip replaces the previous one at its first cue.
4. Enter the name and choose **Preview Overlay**. Use **Hide Overlay Here** at the end of the music if the recording continues through applause.
5. Save the project, then choose **Export MP4**.

This version uses timing cues you can adjust. The score recognizer converts notation and lyrics from the printed score. Performance alignment is a separate editing step.

MP4 export requires FFmpeg with the libx264 encoder. Homebrew users can install it with `brew install ffmpeg`. The app looks in the usual Homebrew and MacPorts paths. Set `SCORE_RIBBON_FFMPEG` when launching from Terminal to use another executable.

## Recognize notes and lyrics

Choose a PDF, enter an OCR language such as `eng` or `ita+eng`, and select **Recognize to MusicXML**. Select a name for a new output folder. The app saves editable MusicXML, the Audiveris correction project, and an analysis log. Open the MusicXML in a notation editor to review the rhythms, part assignments, and lyric syllables. Export a PDF from that editor to use the revised engraving as the video overlay.

Install [Audiveris 5.11.0](https://github.com/Audiveris/audiveris/releases/tag/5.11.0) in Applications or select its app bundle in **OCR Setup**. A prebuilt distribution with a Recognition folder can use the Audiveris bundle and language models in that folder. Add languages using Audiveris or choose a folder with the full [Tesseract language data](https://github.com/tesseract-ocr/tessdata). Audiveris 5.11 expects models that include legacy OCR data.

## Build and run

Requires macOS 14 or later and the Swift compiler from Xcode or Xcode Command Line Tools. Run the following from this folder.

```sh
./build.sh
open "build/Score Ribbon.app"
```

The same executable supports both operations from Terminal.

```sh
bin="build/Score Ribbon.app/Contents/MacOS/ScoreRibbon"
"$bin" recognize "Score.pdf" "Recognition Results" ita+eng
"$bin" render "Performance.scoreribbon" "Performance with Score.mp4"
```

Optional environment variables are `SCORE_RIBBON_AUDIVERIS` (the absolute path to the Audiveris executable), `TESSDATA_PREFIX` (the OCR language data directory), and `SCORE_RIBBON_ARCH` (the build architecture). Project paths may be absolute or relative to the project file.

## License

Score Ribbon is MIT-licensed. It runs FFmpeg and Audiveris as separate executables. [Audiveris source and license](https://github.com/Audiveris/audiveris/tree/5.11.0) · [Tesseract language model source and license](https://github.com/tesseract-ocr/tessdata) · [FFmpeg source and license](https://ffmpeg.org/legal.html)
