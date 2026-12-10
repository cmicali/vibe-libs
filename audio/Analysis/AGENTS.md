# audio/Analysis

Tempo, musical key, and the beat grid from mono PCM. It depends on `audio/AudioTypes` alone, for the key. It holds `AudioBPMAnalyzer`, `AudioKeyAnalyzer`, and `AudioBeatGridAnalyzer`, in Objective-C++ over Accelerate, `AudioBeatGrid`, the grid's value, and `AnalysisFramerMath.h`, the stream framer the first two run behind. The first two came from Vibe. Nothing here logs.

## How an app uses it

**Each analyzer streams.** Make one at the file's sample rate. Feed it mono float32 blocks in file order, of any size. Call `finish` once, after the last block. Tempo answers 0 when it finds none. Key answers `VibeMusicalKeyNone`. The grid answers no grids.

**None reads a file.** An app feeds them from a decode it already runs, so analysis costs no second read. An app attaches them to its waveform decode as observers, and the decode knows none of the classes (the plan's seam 17). The binding lives in the app. A window of a file, such as a CUE row, is analyzed by feeding only its frames.

**Which analyzers run is the app's choice.** All three build on both platforms.

**TRAP: a `VibeMusicalKey` of 0 is C major** (`audio/AudioTypes`). `finish` answers `VibeMusicalKeyNone` explicitly. A holder of its result must start at `VibeMusicalKeyNone` too.

## Tempo

While streaming it builds a power-spectrum spectral-flux onset envelope over 1024-sample frames at a 512 hop. At the end it runs autocorrelation and a harmonic comb over 60–200 BPM. A time-domain phase comb finds the best-aligned grid of each top candidate and its metrical relatives, over a window of at most 40 seconds. A learned picker chooses among those grids. An interpolated fine pass then polishes the winner's period. Below `kMinConfidence` it returns 0. Noise, speech, and rubato land there.

**`finishRanked` answers every tempo the picker weighed, likeliest first.** An app offers the rest when the first is wrong. Each one gets the fine pass, so an alternative is as precise as the winner. A tempo within 4% of a likelier one is left out, and at most five are kept. The first is what `finish` answers.

**`weighedCandidates` is every candidate the picker weighed, with its features.** An app reports them with a tempo it trusts, such as a BPM tag or the user's pick. The picker can then be refitted on a user's music without its audio. Vibe's beta tempo report is the one reader.

**`tempo:atOctaveForGenre:` moves an analyzed tempo an octave when the file's genre tag says it slipped.** Hip-hop and R&B above 150 BPM are halved. Drum and bass below 120, and house, techno, and trance below 95, are doubled. The tag is free text, so it is matched on its words. An app applies it to the analyzed tempo only, never to a tagged one. Scored on GiantSteps' Beatport genres, GTZAN's genre folders, and a '90s folder's free-text tags, Accuracy1 went from 85.6% to 87.1%, 70.9% to 71.2%, and 86.3% to 89.4%. It broke 6 GiantSteps tracks, each annotated at half-time, and fixed 16. Making each genre's tempo fall inside a range broke more than it fixed. GiantSteps marks some drum and bass at 87, and GTZAN's hip-hop reaches 134. Each genre is parsed once and kept, up to 4,096 genres, since an app may apply the rule to every row of a sort, and a parse costs about 10 µs.

**The comb's peak is its strongest local maximum.** A score still rising at the edge of the range is usually a tempo past it, such as a quickstep above 200 BPM. The tempo's relatives inside the range are then still candidates. Refusing those tracks cost 1.4 points of Accuracy1 across the corpora below.

**The picker is a weighted sum, `kPickerWeights`.** It scores each candidate's grid on its envelope sum and beat count, its tempo, its comb score, and what falls between its beats. Those are the envelope a quarter, a half, and three quarters of a beat on, and the strongest offbeat and where it falls. It also scores how the beats vary and correlate at 1, 2, and 4 beats, and the onsets per second. Four of these features are also weighted by tempo. The offbeat terms tell a slow tempo's strong in-between beats from a fast tempo's own beats. The beat correlations tell a bar's pattern from a half-bar's.

The weights were fitted as a softmax over each track's candidates, on all seven corpora under Measuring. A candidate within 4% of the annotation is a right answer. Each feature is centered within its track and scaled by its spread across candidates. The fit is L2-regularized at 0.01. Each corpus counts by its size. Weighting them equally cost GiantSteps 7 points held out. **Hip-hop counts six times**: GTZAN's hip-hop tracks and Groove's hip-hop drum tracks. Most music an app's users mix is dance music or hip-hop. Counted once, boom-bap near 90 BPM read at double. On a private folder of 226 '90s hip-hop and R&B tracks the fit never saw, that weighting took Accuracy1 from 78.8% to 86.3%. Held out, it cost GiantSteps 0.7 points and Ballroom 1.2. A term that is the same for every candidate of a track drops out, so the table keeps only the raw weights. Vibe's `scripts/analysis/fit-tempo-picker.py --group-weight hiphop=6` refits them, and its `docs/future/tempo-accuracy.md` says where the corpora come from.

**Held out, the picker beat the old pick on five corpora of seven.** Each corpus was scored by a picker trained on the other six. GiantSteps lost one track, and Candombe lost 2 of 35. It replaced a Gaussian tempo prior and a grid normalization exponent, which were tuned on GiantSteps and read most music below 100 BPM at double.

**The candidates bound the accuracy.** The true tempo is among them for 96.6% of GiantSteps, 85.6% of GTZAN, and 78.1% of Ballroom. Most of Ballroom's misses are quicksteps above 200 BPM and waltzes in 3/4.

The summation order and the double accumulators are **accuracy-bearing**. Changing them changes results.

**`firstBeatTime` keeps the winner's phase**, which the phase comb finds and used to drop. It is the winning grid's first beat, carried back from the window to within one beat of 0. An envelope sample is timed at its frame's center, and a decimated file adds the filter's center. On the middle 40 s, where the comb looked, it is good to about two hops, 23 ms at 44.1 kHz. A click track put it 18 ms late. Away from there it drifts by the tempo's error. The beat grid starts from it on the middle. Keeping it changes no sum, so every tempo is the same as before.

## Beat grid

**`AudioBeatGrid` is where a track's beats fall, as a list of anchors.** Each anchor is a beat's time in seconds, its number, its place in its bar, and the bar's length from there on. Between anchors the beats are even. After the last one they follow `finalTempo`. A steady grid is one anchor, so it stays exact to its last beat. A tempo that drifts, a break, a change of meter, and a user's edit are each an anchor. `timeOfBeat:`, `beatAtTime:`, and `barBeatOfBeat:` read it. Its property list has a version number of its own, and a reader refuses a later version.

**`AudioBeatGridAnalyzer` streams like the others, and feeds an `AudioBPMAnalyzer` of its own.** So its tempo is exactly the tempo analyzer's for the same samples. An app that runs both runs the tempo twice, about a tenth of a decode. Beside it, the grid keeps two envelopes a millisecond apart: the energy from 2 to 8 kHz, through a high-pass and a low-pass in series, and below 150 Hz, through a fourth-order low-pass. Each sample runs the filters on its own, in order, so the block sizes never reach a result, though the grid runs behind no framer. The envelopes take two floats a millisecond, about 29 MB an hour, until `finish`.

**At `finish` it fits one line through the high band's attacks at the tempo's beats.** An attack is the rise of the band's level in dB, over a 4 ms average, weighted by its loudness. Each beat's onset is its strongest attack near the line, to a fraction of a millisecond. The weakest 40% are left out, the line is fitted by weighted least squares, and onsets that miss it by more than four median misses and 2 ms are dropped. The first round searches 0.15 of a beat each way, within 20 s of the track's middle, where the tempo analyzer found its phase. The tempo analyzer can be 0.15 BPM off, and over six minutes that is most of a beat, so a first round over the whole track chases the wrong onsets. Then 60 s, then the whole track, a tenth of a beat each way.

**Then the low band decides beat or offbeat.** A line through a steady hat fits as well as one through the kick. So the grid compares the low band's attacks on its beats with those half a beat on, and moves half a beat when the other side is 1.5 times stronger. The kick's body peaks late, so each beat's window runs from an eighth of a beat before it to a quarter after. **At that margin it rarely fires on the corpora**: with it off, they score the same. It does put a click track with loud offbeat hats back on the kick. The half-beat misses left need more than the low band (Measured worse).

**It answers three grids: at the tempo, at half of it, and at double it.** An app shows the one that matches the tempo it shows, a tag's or the analyzed one after the genre rule. Half keeps the beats, even or odd, whose low band is stronger. Double adds the beats halfway between. `confidence` is the share of the track's onsets, weighted by strength, within 5 ms of the grid, times the low band's share on the grid's side. It is measured on the grid at the tempo, and the half and double grids carry the same number. **The three grids start their bars at the same moment**, so switching between them never moves the bar. Each has four beats a bar.

**The bar's first beat is a guess for now**: the first beat whose energy reaches a tenth of the median beat's. It is marked a guess, with a `barConfidence` of 0.25. It is right on about half of Ballroom's clips, and at chance on GTZAN's, which are cut from the middle of songs.

## Key

A chromagram over FFT frames of about 0.75 s folds each bin's magnitude onto its nearest semitone's pitch class, within 55–3520 Hz. Each frame is normalized to one vote. At the end it is correlated against the 24 rotations of Sha'ath's EDM-tuned major and minor profiles. Below a correlation gate it returns `VibeMusicalKeyNone`.

Three constants carry the accuracy, all swept on GiantSteps:

- **`kHarmonicWeight`** (0.5) is worth 8 MIREX points on its own. It credits each peak to the fundamentals it could be a *harmonic of*: the note a fifth below, its 3rd harmonic, and a major third below, its 5th. Without it every note makes its own major third, and the chroma drifts major.
- **`kBassTonicWeight`** (0.15). A second chroma over the bass band (`kBassMaxHz`, 250 Hz) votes on which note the bassline treats as the root. It *supplements* the full-range chroma. Band-limiting the whole chroma measured far worse.
- **`kModeThirdWeight`** (0.45) scores the minor third against the major third. In a bare 12-bin correlation, the interval that defines the mode is one bin among twelve.

The last two exist because profile correlation finds a *scale*, not a tonal center. The relative, dominant, and subdominant keys share many scale notes. Those confusions dominated the errors. The scoring is additive over a correlation in [-1, 1]. **The confidence gate stays on the correlation alone.** It answers whether the track is tonal at all, which the other two terms cannot.

Frames are normalized to one vote and **never log-compressed**. Compressing raw magnitudes squashes loud passages harder than quiet ones.

`tuningCents` is a diagnostic, valid after `finish`. It is the mean distance of the analyzed content from equal temperament.

## Cost

Both analyzers together run at roughly 6,000x realtime in Release, about a fifth of the decode Vibe feeds them from.

At 44.1 kHz, the FFT rates are about 86 1024-point transforms per second for tempo and 2.7 32768-point transforms for key. Cheaper means fewer or smaller frames. **The tempo analyzer decimates a file at 88.2 kHz or more by a power of two first.** It runs a windowed-sinc FIR through `vDSP_desamp` and carries its history across appends, since its frame and hop are in samples. At 96 kHz that halves its cost with Accuracy1 unchanged. 44.1 and 48 kHz files take no filter and no copy.

Four measured rules hold the current floor:

- **The spectral reductions go through vDSP.** A per-sample branch does not predict, and a single accumulator serializes on float-add latency.
- **Touch only the band that votes.** The key's chroma band is a sixth of its spectrum, and the magnitude and fold passes run over it alone.
- **A scatter becomes a run.** Within the band each semitone's bins are contiguous, so the chroma fold is one reduction per semitone. The phase comb is swept **a beat at a time rather than a phase at a time**. One vDSP add per beat scores every phase at once.
- **`vDSP_DFT` is not a drop-in win over `vDSP_fft_zrip`.** It takes a third off the key's 32768-point frames and *loses* on tempo's 1024-point ones. Microbenchmarks mislead here. Measure a real decode.

**Decimating for the key analyzer would not make it cheaper**, despite its 3520 Hz ceiling. Even a short FIR runs on every sample. It would cost more than the whole analyzer, which pays for its big FFT only 2.7 times a second.

**The beat grid costs about three times the tempo analyzer**, since it runs one inside it. On a 44.1 kHz FLAC it retires 403 million instructions against the tempo's 135 million, at about 1,800x realtime. A decode with the tempo and key analyzers retires about 30% more instructions with the grid riding it. Its four biquads run in two double lanes, one band in each, which took 41% off the instructions of four scalar ones. What is left is a serial chain: each sample's output feeds the next, so the filters wait on their own latency. A run at a lower rate for the low band, or float lanes, would change the grids, so either needs the corpora again.

## The framing guarantee

**The block sizes an app feeds never reach a result.** So a file's tempo and key do not depend on its codec's packet size. `VibeAnalysisFrameStream`, in `AnalysisFramerMath.h`, is the one home of that guarantee. It frames a mono stream into fixed windows at a fixed hop, and calls its block once per complete frame. It splices only the frames that straddle a buffer boundary, into a carry the caller owns. Every later frame is read in place from the caller's buffer, so a block is never copied whole. The carry stays under one frame, and the owner reserves twice the frame so the splice never reallocates. It is a C++ template, so only Objective-C++ and C++ can include it.

**TRAP: `0 < hopSize <= frameSize` is a precondition of the arithmetic.** Past it, a short buffer wraps `frameCount - base` into a huge resize and an overread, and a zero hop never advances. Both analyzers satisfy it. The guard returns nothing instead, so a future caller gets no frames rather than undefined behavior.

**The framer stays here, not in `audio/DSP`.** The analyzers are its only users. In DSP it would make this piece depend on DSP, and so on r8brain, for nothing.

## Measuring

**A change meant to be exact must leave every answer identical.** Vibe's `vibe-perf` skill proves it: `VibeBenchComponents --analyze` prints each file's tempo and key through Vibe's real decode, at two commits, over the GiantSteps sets. A change meant to move the answers is scored with Vibe's `scripts/analysis/validate-tempo.py` and `validate-key.py`. Key is scored on GiantSteps. Tempo is scored on seven corpora: GiantSteps, GTZAN, Ballroom, the Groove MIDI Dataset, BRID, GuitarSet, and Candombe. GiantSteps is electronic dance music alone. GTZAN spans ten genres. Ballroom is dance styles, Groove is drums, BRID and Candombe are Brazilian and Uruguayan percussion, and GuitarSet is solo guitar. No dataset is vendored anywhere.

Tempo scores the MIREX metrics: Accuracy1 within 4%, and Accuracy2, which forgives 1/3, 1/2, 2, and 3x. Key scores the MIREX weighting: 1.0 exact, 0.5 a fifth, 0.3 relative, and 0.2 parallel. The tempo baseline is in this table. Accuracy1 is first and Accuracy2 second.

| Corpus | Files | Accuracy1 | Accuracy2 |
| --- | --- | --- | --- |
| GiantSteps | 652 | 85.6% | 94.6% |
| GTZAN | 998 | 70.9% | 88.7% |
| Groove | 375 | 82.4% | 95.2% |
| Ballroom | 698 | 64.0% | 81.4% |
| BRID | 93 | 91.4% | 97.8% |
| GuitarSet | 360 | 70.3% | 83.3% |
| Candombe | 35 | 97.1% | 100.0% |

These are scored on the corpora the picker was fitted on. Held out, the same fit scored 84.4% on GiantSteps, 69.7% on GTZAN, 80.3% on Groove, 62.6% on Ballroom, 90.3% on BRID, 66.1% on GuitarSet, and 97.1% on Candombe. The key baseline is **61.3% weighted and 54.7% exact** over 602 files.

**The beat grid is scored with Vibe's `scripts/analysis/validate-beats.py`**, on the five corpora with marked beats. Of the three grids, it scores the one within 4% of the marked beats' tempo. A file with none that close is an octave miss, which is the tempo's error, not the grid's. Each file is on the beat, a quarter off, or half off, by the median distance of its marked beats from the grid's. The F-measure pairs beats within 70 ms, and keeps the first 5 s, which the field's usual score drops. The bias is the median offset of the files on the beat, marked minus grid. Groove's beats are its drummers' click, so its bias and spread are exact. The others were tapped, and good to 10 or 20 ms.

| Corpus | Files | On the beat | A quarter off | Half off | Octave or none | F-measure, mean | Bias | Spread, median | Bar right |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Groove | 375 | 80.3% | 6.1% | 8.5% | 5.1% | 0.852 | +16.1 ms | 2.9 ms | 25.9% |
| GTZAN | 998 | 75.5% | 8.9% | 4.5% | 11.1% | 0.839 | +11.0 ms | 7.8 ms | 26.8% |
| Ballroom | 698 | 72.8% | 7.2% | 4.4% | 15.6% | 0.870 | −4.2 ms | 7.6 ms | 55.9% |
| BRID | 93 | 84.9% | 10.8% | 2.2% | 2.2% | 0.796 | −0.5 ms | 12.0 ms | no bars |
| Candombe | 35 | 0% | 97.1% | 0% | 2.9% | 0.300 | | | |

**Candombe's performances speed up over several minutes**, and one tempo can't follow them. A grid with an anchor where the tempo bends can, and finding those is later work. **Groove's bar is likely at chance because its grid sits 16 ms early**: the click's first beat then falls before 0, so the guess calls the second beat the bar's first. GTZAN's clips are cut from the middle of songs, so a guess from where the music comes in can do no better than chance there.

## Measured worse: do not retry blind

For the beat grid, each scored on Groove and Ballroom:

- **The fit's first round over the whole track.** A tempo 0.15 BPM off walks most of a beat over six minutes, and the fit then follows the wrong onsets, so a long track kept most of the tempo analyzer's error. The corpora's clips are too short to show it.
- **A first round a quarter of a beat wide.** It reaches a sixteenth note, and drum grooves locked there: 38 of Groove's 375 takes sat a quarter of a beat off, against 23 at 0.15.
- **The tempo analyzer's phase and tempo as the grid, unfitted.** They are good to two hops on the middle 40 s, and drift by the tempo's error away from there. On a hand-checked track it was also half a beat off. The fit is what reaches a few ms over the whole track.
- **A finer spectral flux for the onsets.** A 128-sample hop cost four times the transforms and placed beats no better than the 512-sample envelope, on 42 tracks.
- **The low band's attack as the beat's time.** It reads about 60 ms late, and its spread is wider than the high band's.
- **Folding the whole track at the tempo to find its phase**, in place of the tempo analyzer's. On 24 lossless tracks it missed by over 40 ms as often, 9 times to 8, so it buys nothing over the phase the comb already chose.
- **The bar from the low band's strength every fourth beat, or from its attack.** Against another app's bars on 73 dance tracks, they agreed 35% and 24% of the time. Calling the first beat where the music comes in the bar's first agreed 82%.
- **Letting the low band always pick beat or offbeat**, a margin of 1.0. The half-beat misses went from 29 to 53 on Groove and from 31 to 68 on Ballroom. Kicks fall off the beat in grooves and in Latin dances. A small rule learned on the corpora's beats, over both bands and the tempo analyzer's phase, is the next thing to try.

For tempo: a phase comb weighted across per-band onset envelopes. Five bands were tried, with edges at 150, 500, 2500, and 6000 Hz. In every band, the in-between beats of a true slow tempo carried about as much energy as those of a true fast one. Hats are not what doubles a slow track. Tuned on half of each corpus and scored on the other half, the bands gained about two GTZAN points over retuning the constants alone. That does not pay for a second envelope and its constants. Given to the learned picker as ten more features, the bands gained nothing held out.

For the envelope: a 512-sample frame lost 5 points on Ballroom and 10 on BRID. A 256 hop, the one before 512, cost twice the FFTs. Against the 512 hop it scored 7.5 points better on BRID, 1.7 worse on Ballroom, and about even elsewhere.

For the picker: lowering `kMinConfidence` to 1.15 or to nothing gained 0.1 points. Weighting each corpus equally in the fit cost GiantSteps 7 points held out. Every feature times tempo gained less than the four kept. A picker with one hidden layer of 8 units scored 4 points worse held out, averaged over the corpora. A kick test gained too little. It took the power below 110 Hz per hop, and gave the picker the share of each grid's beats and half-beats where that power rises 7 dB and dips again. Held out, it gained 12 tracks of 3,212, most of them on Groove, and lost 3 on GTZAN. That does not pay for a second envelope and three thresholds.

For key: narrowing the chroma band; restricting to spectral peaks, since the run-at-a-time fold cannot express a per-bin test; log-compressing the chroma at any strength; and the Krumhansl-Kessler, Temperley, and flat-diatonic profile pairs.

**Tuning correction is not worth building.** The mean offset from equal temperament is −0.2 cents median over the corpus and never exceeds ±1.8. It cannot see gross detuning. A track more than `kMaxCentsFromSemitone` (35) off has every bin rejected and shows no key.

## Tests

`Tests/audio/Analysis/` holds the tests of the three analyzers, the grid's value, and the framer. The grid's tests feed drum tracks of kicks, clicks, and hats, and check the beats to 2 ms, that every block size gives the identical grids, that loud offbeat hats leave the grid on the kick, half and double, and where the bar starts. `AudioBeatGridTests` pins how anchors read and the property list. The analyzers' tests feed synthesized click tracks and chords in arbitrary block sizes, so they pin the framing guarantee end to end. `AnalysisFramerMathTests` pins the framer's arithmetic at block sizes a decoder is unlikely to produce but a caller may, and at the edges of its precondition. They also check the tempo at 96 and 192 kHz, that a short or empty input finds nothing, and how genre tags written many ways move a tempo an octave. The minimal consumer finds a click track's tempo, as an app would.
