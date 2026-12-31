# Speech to Text in Vaulty

Open **Speech to Text** for searchable history and your dictionary. To dictate, stay in the app where you are writing. **Hold Fn** to record, release to transcribe and paste, or press **Esc** to cancel. If you switch apps before insertion, the result stays on the clipboard instead of being pasted into the new app.

- **Enable dictation** once. Vaulty restores the selected engine and shortcut when it opens. With the local engine the model stays loaded, but the microphone is idle between holds. Turning dictation off also disables automatic start.
- In Fn mode the indicator appears above the Dock on the display containing most of the front window. If the window can’t be located it follows the pointer. While recording, each new microphone peak enters on the right. Silence settles to dots. Hover and click the gear for **Dictation settings**. Release Fn or press Esc to hide the indicator. Reduce Motion disables scrolling.
- **Standalone running** means the separate WhisperFlow process handles Fn and its own history. Stop it before enabling Vaulty’s Fn listener. The [optional standalone meter](DictationAgent/README.md#standalone-meter) sends levels directly from that existing capture. Without it, macOS 14.2 or newer can report recording activity only: the indicator stays flat instead of simulating speech.

Vaulty needs microphone access to capture speech and Accessibility access for the global shortcut and insertion. If macOS asks for Input Monitoring, grant it to the indicated host and reopen the app.

## Engines and shortcut

- **WhisperFlow · Local** uses Cohere Transcribe 2 (4-bit), the English model in the existing WhisperFlow setup. The model loads from the local cache when Vaulty's worker starts. Turning Vaulty dictation off releases that copy only.
- **OpenAI API** offers GPT Transcribe and GPT-4o Mini Transcribe. Save a transcription API key in Settings. Vaulty stores it in macOS Keychain and sends the completed WAV to OpenAI when dictating in this mode. This uses a separate credential from Momentum.
- Both modes use the audio and keyboard dependencies in the WhisperFlow Python environment on this Mac. See [runtime prerequisites](DictationAgent/README.md).
- **Hold Fn** is the default for a new setup. Vaulty checks for a running standalone listener before taking Fn, including at relaunch. Disable dictation to change the engine or shortcut. Turning off **Hold Fn** opts into the floating button instead: hold and release, or click to start and click again to finish.

## Transcription log and dictionary

In **History**, search, select, copy, or delete the latest 500 saved transcripts, newest first. Turn off saving in Settings to pause future entries. Use **••• → Clear history** to remove saved Vaulty entries after confirmation.

**Import WhisperFlow history** appears in empty History or its **•••** menu when the local standalone journal exists. It reads the latest 500 final texts and timestamps, merges them into Vaulty's log, and skips entries already imported. This action is optional. The source database is opened read-only.

Under **Dictionary**, enter a spoken name or phrase and the spelling or expansion you want. Vaulty applies personal replacements on the next transcription. History and dictionary files are in the user's Library/Application Support/Vaulty/Dictation folder. Vaulty does not keep an audio archive.

## Verification

Run the worker tests and the native self-test against an isolated directory.

~~~sh
python3 -B -m unittest scripts.test_dictation_agent
swift build --product vaulty-app
.build/debug/vaulty-app --dictation-self-test "$(mktemp -d)"
~~~

The native fixture exercises the worker control pipe, level events, local persistence, paused history, read-only import, deduplication and recovery. The worker suite covers capture ownership, Fn/Esc, API response handling, dictionary replacements, focus changes and WAV cleanup.
