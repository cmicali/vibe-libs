# audio/Analysis

Tempo, musical key, and the beat grid from mono PCM. It depends on `audio/AudioTypes` alone, for the key. It holds `AudioBPMAnalyzer`, `AudioKeyAnalyzer`, and `VibeBeatGridAnalyzer`, in Objective-C++ over Accelerate, `VibeBeatGrid`, the grid's value, and `AnalysisFramerMath.h`, the stream framer the first two run behind. The first two came from Vibe. Nothing here logs.

## How an app uses it

**Each analyzer streams.** Make one at the file's sample rate. Feed it mono float32 blocks in file order, of any size. Call `finish` once, after the last block. Tempo answers 0 when it finds none. Key answers `VibeMusicalKeyNone`. The grid answers no grids.

**None reads a file.** An app feeds them from a decode it already runs, so analysis costs no second read. An app attaches them to its waveform decode as observers, and the decode knows none of the classes (the plan's seam 17). The binding lives in the app. A window of a file, such as a CUE row, is analyzed by feeding only its frames.

**Which analyzers run is the app's choice.** All three build on both platforms.

**TRAP: a `VibeMusicalKey` of 0 is C major** (`audio/AudioTypes`). `finish` answers `VibeMusicalKeyNone` explicitly. A holder of its result must start at `VibeMusicalKeyNone` too.

## Tempo

While streaming it builds a power-spectrum spectral-flux onset envelope over 1024-sample frames at a 512 hop. At the end it runs autocorrelation and a harmonic comb over 60–200 BPM. A time-domain phase comb finds the best-aligned grid of each top candidate and its metrical relatives, over a window of at most 40 seconds. A learned picker chooses among those grids. An interpolated fine pass then polishes the winner's period. A track longer than 40 seconds has its period fitted again over 80 s, 160 s, and the whole track. Below `kMinConfidence` it returns 0. Noise, speech, and rubato land there.

**`finishRanked` answers every tempo the picker weighed, likeliest first.** An app offers the rest when the first is wrong. Each one gets the fine pass, so an alternative is as precise as the winner. A tempo within 4% of a likelier one is left out, and at most five are kept. The first is what `finish` answers.

**`weighedCandidates` is every candidate the picker weighed, with its features.** An app reports them with a tempo it trusts, such as a BPM tag or the user's pick. The picker can then be refitted on a user's music without its audio. Vibe's beta tempo report is the one reader.

**`tempo:atOctaveForGenre:` moves an analyzed tempo an octave when the file's genre tag says it slipped.** Hip-hop and R&B above 150 BPM are halved. Drum and bass below 120, and house, techno, and trance below 95, are doubled. The tag is free text, so it is matched on its words. An app applies it to the analyzed tempo only, never to a tagged one. Scored on GiantSteps' Beatport genres, GTZAN's genre folders, and a '90s folder's free-text tags, Accuracy1 went from 85.6% to 87.1%, 70.9% to 71.2%, and 86.3% to 89.4%. It broke 6 GiantSteps tracks, each annotated at half-time, and fixed 16. Making each genre's tempo fall inside a range broke more than it fixed. GiantSteps marks some drum and bass at 87, and GTZAN's hip-hop reaches 134. Each genre is parsed once and kept, up to 4,096 genres, since an app may apply the rule to every row of a sort, and a parse costs about 10 µs.

**The comb's peak is its strongest local maximum.** A score still rising at the edge of the range is usually a tempo past it, such as a quickstep above 200 BPM. The tempo's relatives inside the range are then still candidates. Refusing those tracks cost 1.4 points of Accuracy1 across the corpora below.

**The picker is a weighted sum, `kPickerWeights`.** It scores each candidate's grid on its envelope sum and beat count, its tempo, its comb score, and what falls between its beats. Those are the envelope a quarter, a half, and three quarters of a beat on, and the strongest offbeat and where it falls. It also scores how the beats vary and correlate at 1, 2, and 4 beats, and the onsets per second. Four of these features are also weighted by tempo. The offbeat terms tell a slow tempo's strong in-between beats from a fast tempo's own beats. The beat correlations tell a bar's pattern from a half-bar's.

The weights were fitted as a softmax over each track's candidates, on all seven corpora under Measuring. A candidate within 4% of the annotation is a right answer. Each feature is centered within its track and scaled by its spread across candidates. The fit is L2-regularized at 0.01. Each corpus counts by its size. Weighting them equally cost GiantSteps 7 points held out. **Hip-hop counts six times**: GTZAN's hip-hop tracks and Groove's hip-hop drum tracks. Most music an app's users mix is dance music or hip-hop. Counted once, boom-bap near 90 BPM read at double. On a private folder of 226 '90s hip-hop and R&B tracks the fit never saw, that weighting took Accuracy1 from 78.8% to 86.3%. Held out, it cost GiantSteps 0.7 points and Ballroom 1.2. A term that is the same for every candidate of a track drops out, so the table keeps only the raw weights. Vibe's `scripts/analysis/fit-tempo-picker.py fit --group-weight hiphop=6` refits them, and its `docs/future/tempo-accuracy.md` says where the corpora come from.

**Held out, the picker beat the old pick on five corpora of seven.** Each corpus was scored by a picker trained on the other six. GiantSteps lost one track, and Candombe lost 2 of 35. It replaced a Gaussian tempo prior and a grid normalization exponent, which were tuned on GiantSteps and read most music below 100 BPM at double.

**The choice costs more than the candidates.** The true tempo is among them for 89.1% of GTZAN and 86.4% of Ballroom, and the picker finds 70.9% and 64.0%. Most of Ballroom's missing candidates are quicksteps above 200 BPM and waltzes in 3/4.

The summation order and the double accumulators are **accuracy-bearing**. Changing them changes results.

**The wider fits are what make a long track's tempo exact.** Over the comb's 40 s, a tempo 0.05 BPM off moves the beats too little to see. Over six minutes it moves them most of a beat. Each fit measures where every eight beats land against the grid so far, to a fraction of an envelope sample, and draws a line through those offsets. It is the beat grid's whole-track fit, over the envelope this analyzer already holds. A fit counts only when 90% of the groups that sound land within 10 ms of its line. A tempo that drifts or steps fails that, and keeps the narrower answer. A failed window does not end the pass, since a longer one averages over a change of drums. A clip of 40 s or less takes no wider fit, so its answer is the comb's.

**A tempo moves to a whole or half BPM only when its beats can't tell the two apart.** It must be within 0.012 BPM, over a fit of at least 150 s, with the beats within 25 ms to both ends of it. A true 130.03 stays 130.03.

Scored with Vibe's `validate-tempo-precision.py`, on generated tracks of 5 to 8 minutes, and on real tracks with a whole-number BPM tag. The held-out seeds and the real tracks here chose nothing:

| Tracks | Within 0.01 BPM before | After |
| --- | --- | --- |
| 49 steady, generated, held out | 33% | 96% |
| 21 of a changing tempo, generated, held out | 10% | 38% |
| 190 real, against the tag | 29% | 83% |

**`firstBeatTime` keeps the winner's phase**, which the phase comb finds. It is the winning grid's first beat, carried back from the window to within one beat of 0. An envelope sample is timed at its frame's center, and a decimated file adds the filter's center. On the middle 40 s, where the comb looked, it is good to about two hops, 23 ms at 44.1 kHz. A click track put it 18 ms late. Away from there it drifts by the tempo's error. The beat grid starts from it on the middle. It changes no sum, so it never moves a tempo.

## Beat grid

**`VibeBeatGrid` is where a track's beats fall, as a list of anchors.** Each anchor is a beat's time in seconds, its number, its place in its bar, and the bar's length from there on. Between anchors the beats are even. After the last one they follow `finalTempo`. A steady grid is one anchor, so it stays exact to its last beat. A tempo that drifts, a break, a change of meter, and a user's edit are each an anchor. `timeOfBeat:`, `beatAtTime:`, and `barBeatOfBeat:` read it. Its property list has a version number of its own, and a reader refuses a later version.

**`VibeBeatGridAnalyzer` streams like the others, and feeds an `AudioBPMAnalyzer` of its own.** So its tempo is exactly the tempo analyzer's for the same samples. An app that runs both runs the tempo twice, about a tenth of a decode. Beside it, the grid keeps two envelopes a millisecond apart: the energy from 2 to 8 kHz, through a high-pass and a low-pass in series, and below 150 Hz, through a fourth-order low-pass. Each sample runs the filters on its own, in order, so the block sizes never reach a result, though the grid runs behind no framer. The envelopes take two floats a millisecond, about 29 MB an hour, until `finish`.

**At `finish` it fits one line through the high band's attacks at the tempo's beats.** An attack is the rise of the band's level in dB, over a 4 ms average, weighted by its loudness. Each beat's onset is its strongest attack near the line, to a fraction of a millisecond. The weakest fifth are left out, a line is fitted, and onsets that miss it by more than four median misses and 2 ms are dropped. The tempo's whole-track fit draws its line the same way (`AnalysisLineMath.h`). The first round searches 0.15 of a beat each way, within 20 s of the track's middle, where the tempo analyzer found its phase. Where the tempo analyzer's whole-track fit was refused, its tempo can be 0.15 BPM off. Over six minutes that is most of a beat, and a first round over the whole track chases the wrong onsets. Then 60 s, then the whole track, a tenth of a beat each way.

**Then the low band decides beat or offbeat.** A line through a steady hat fits as well as one through the kick. So the grid compares the low band's attacks on its beats with those half a beat on, and moves half a beat when the other side is 1.5 times stronger. The kick's body peaks late, so each beat's window runs from an eighth of a beat before it to a quarter after. **At that margin it rarely fires on the corpora**: with it off, they score the same. It does put a click track with loud offbeat hats back on the kick. A rule over both bands and the tempo analyzer's offbeat cut the half-beat misses left on the corpora, and moved dance tracks onto their open hats, so it was left out (Measured worse).

**A lone bass attack after silence can put a weak fit back on the beat.** The first fit can miss an attack outside its search window. When less than 10% of the high band's attack weight falls within 5 ms of the line, the analyzer checks the entrance. Both bands must start at least 20 dB below their track means for 50 ms. Over the next 50 ms the low band must average at least its track mean and the high band must stay 20 dB down on average. The first crossing of the low band's mean gives a second possible beat at the fitted tempo. The crossing must fall outside the first fit’s search window around the nearest beat. A late bass attack can otherwise pull a good grid off the beat. The bar scorer must put that beat first in its bar. Moving every weak fit to the first bass sound also moved good grids onto pickups.

**A steady offbeat can look like the beat.** For a track at least 192 bars long with at least a quarter of the high band's attack weight within 5 ms of the grid, compare adjacent bars at each sixteenth note. Sum the fourth powers of the differences in log levels so large changes count more. Each band gets an equal vote. The single-bar comparison can move the downbeat if one subdivision wins outright and the first sound falls within a tenth of a beat of it. The first sound is where either band comes within 30 dB of its track mean. Keep the tempo, and keep the fitted beats when only the bar changes. On the development set, 81 of the 83 changed grids put a majority of the marked downbeats first in their bars, so these grids get 0.9 bar confidence.

**A pickup can put the first sound before beat one.** For a fit with beat confidence at least 0.4 and at least 128 bars, compare windows of one beat, one bar, two bars, and four bars. All four comparisons must pick the same sixteenth outright. Keep the grid if the entrance already agrees with its downbeat. Without agreement from the entrance, move only the bar number. Below 192 bars, the entrance must also fall in or before the first bar being scored. If it misses the proposed downbeat, it must precede the first fitted beat by more than a tenth of a beat. On the development set, 28 of the 30 additional corrections put most marked downbeats on beat one. These also get 0.9 bar confidence.

**A fit near the middle can drift by a beat at the ends.** When less than a quarter of the high attack weight lands within 5 ms of the line on a track of at least 128 bars, also try fitting from the opening. A clear attack must come within the first beat period and outside the first fit's search window. Starting from the original tempo estimate, fit the first 32, 64, 128, then 256 beats and finally the whole track twice. The new period must stay within 1% of the estimate. The grid must start within a tenth of a beat of the attack, catch at least 35% of the high attack weight, and reach 0.3 beat confidence. Keep the original grid if a slower pulse at two beats for three or three for four scores higher on both high attack share and low attack weight per beat. All 19 accepted development grids put most marked downbeats on beat one. They get 0.9 bar confidence. The raw tempo estimate stays unchanged.

**The first audible sound can be too quiet to time the beat.** If neither recovery above applies and confidence is below 0.4, try fitting from the first sound within 10 dB of either band's mean. It must arrive in the first bar of a track at least 128 bars long. Keep a supported grid that already covers this attack. At least three of the four section comparisons must agree on a new downbeat outside the old search window. The share of high attack weight on the line must improve by more than ten percentage points. Below 50% all four comparisons must agree. Keep the old grid if the bass clearly favors the offbeat or if both bands favor a slower pulse. All six new development grids put most marked downbeats on beat one. Like the other section corrections, these get 0.9 bar confidence.

**A short bass attack on the offbeat can hide a longer kick.** If the earlier section checks keep the grid, compare low-band energy over the first quarter of each beat with the same span half a beat later. This check needs at least 128 bars, 0.4 beat confidence, and a quarter of the high attack weight on the grid. The offbeats must carry more than 1.5 times as much bass. Move half a beat only when three section comparisons agree on an offbeat downbeat or one agrees with a clear entrance on the offbeat. With three votes, a clear offbeat entrance before the first fitted beat takes priority for the bar. Keep the tempo. All ten new development grids put most marked downbeats on beat one.

**A section change can peak a sixteenth before the next bar.** After the earlier checks, a fit with at least 128 bars and 0.4 beat confidence can still change its bar number. Keep every beat time. Find the first sound within 10 dB of either band's mean. If it falls within a tenth of a beat of the first fitted beat, two of the four section comparisons must land within a sixteenth of that beat in the bar. For a later entrance, all four must agree within a sixteenth. When the grid calls its first beat beat one and the entrance rounds to a beat in that first bar, four votes for the same exact beat can also identify a pickup. On the development set, 15 of 16 changes put most marked downbeats on beat one. These get 0.9 bar confidence.

**A steady line can follow a subdivision of the beat.** If the earlier checks leave it alone, try the low band by itself on tracks of at least 96 bars with beat confidence of at least 0.3. The first clear sound must miss the fitted beats by more than an eighth of a beat. The bass changes over a beat, a bar, two bars, and four bars must all pick the same sixteenth off the fitted beats. At least two comparisons with both bands must agree. The entrance must fall within a fifth of a beat of that downbeat, or within a sixteenth of a beat of the beat before or after it. Keep the old grid if it carries more than 1.5 times as much kick energy. Otherwise move the beats and the bar together, keep the tempo, and recompute beat confidence.

**A faint intro can hide the beat for several bars.** If the other checks leave a fit below 0.3 confidence, try the first clear attack in the first four bars on tracks of at least 96 bars. It must fall outside the original search window. Keep the new fit only if its period stays within 1% of the estimate, it catches at least 90% of the high attack weight, and both kick attacks and sustained bass favor the beat. At least three section comparisons must pick its first beat. On a track of 128 bars or more with no clear sound in the first bar, a separate check can move the beat halfway without changing tempo. Three comparisons of both bands and three of bass alone must pick the same downbeat. Keep the old beat if its kick energy wins by more than 1.5 times.

**The rules above read where the music comes in, and a pop is not music.** The entrance is the first millisecond where either band reaches a share of its track mean and the sound goes on. Half of the next 20 ms must stay within 10 dB of that share. A click or a pop is over in a few ms. The rules read the entrance at two shares: a faint sound, 30 dB under the mean, and a clear one, 10 dB under. Without the hold, a pop a second before the music cost 61 of 617 dance tracks their bar and moved the beats of 52. With it, 11 fewer bars are right than with no pop. A pop with a low thump still gets through, because it rings in the low band's filter for about 20 ms. A hold of 50 ms caught it, and lost a faint bass entrance that wavers at the share, with that track's beats. A steady noise before the music still hides a faint entrance. The recoveries that need one then leave the first fit alone.

**A rule's bar is sure at 0.9, and a three-beat bar stays a guess.** On the dance tracks kept out of fitting, all 97 bars a rule placed were right. When the three-beat check below marks the bar a guess, a rule keeps it at 0.25.

**Each grid is one anchor.** The fit can put the bar's first beat a few ms before zero. The grid then starts on the next beat, as the bar's second. An app reads a second anchor as a tempo change, so the analyzer never adds one (Measured worse).

**It answers three grids: at the tempo, at half of it, and at double it.** An app shows the one that matches the tempo it shows, a tag's or the analyzed one after the genre rule. Half keeps the beats, even or odd, whose low band is stronger. Double adds the beats halfway between. `confidence` is the share of the track's onsets, weighted by strength, within 5 ms of the grid, times the low band's share on the grid's side. It is measured on the grid at the tempo, and the half and double grids carry the same number. **The three grids start their bars at the same moment**, so switching between them never moves the bar. The one exception is a half grid whose beats skip the bar's first beat, where the bar's kick sits on the other parity from the stronger low band. Its bars start on its beat just before. Each has four beats a bar.

**The bar's first beat is the best of four places, by a weighted sum of four cues.** Each place a bar could start scores:

- **Where the music comes in**: the first beat whose energy reaches a tenth of the median beat's. A beat up to a tenth of a beat before 0 counts, since the grid's attack can sit a few ms before the first sample. Without that, a drum take that starts on its first beat lost it, and Groove's bar was right on 26% of takes.
- **The low band's attack** at each place of the bar: the kick is strongest on the first beat and weakest on the second.
- **The high band's attack**: weakest on the first and third beats, and strongest on the fourth, where a snare or a fill leads into the bar.
- **How much both bands' levels change** from the beat before: a new part starts on the bar's first beat.

Each of the last three is a mean over the track's beats at each place, as a share of its mean over the four, less 1. So a track whose beats all sound alike leaves the choice to the first cue. The 13 weights were fitted as a softmax over the four places on the fit half of Groove, GTZAN, and Ballroom, each corpus counted alike, and are scored on the other half (Measuring). **`barConfidence` is a logistic over the margin between the best place's score and the second's**, fitted on the same half, so a confidence of 0.8 is right about four times in five. A screen shows a bar from 0.5.

**A grid holds four beats a bar, and a three-beat bar is caught, not held.** When a three-beat cycle explains the low band's attacks clearly better than a four-beat one, the bar is marked a guess, at 0.25. That catches about half the waltzes, and one four-beat bar in a hundred.

## Key

Each FFT frame of about 0.75 s is normalized to one vote and summed into one spectrum of the track. Frames are **never log-compressed**. Compressing raw magnitudes squashes loud passages harder than quiet ones. At the end the spectrum is folded onto the 72 notes from A1 to G sharp 7, each bin onto its nearest semitone. A key's score has two parts:

- **The profile correlation**: the 12-bin chroma against the key's rotation of Sha'ath's EDM-tuned major or minor profile. `kHarmonicWeight` (0.5) credits each pitch class to the fundamentals it could be a *harmonic of*: the note a fifth below, its 3rd harmonic, and a major third below, its 5th. Without it every note makes its own major third, and the chroma drifts major.
- **The note weights** (`kNoteWeights`): one for each note by mode, octave, and interval above the tonic, on the square root of the note's share of the energy. Correlation finds a *scale*, not its tonic, and the relative, dominant, and subdominant keys share most of a scale. The same note says different things in the bass and two octaves up.

**The confidence gate stays on the correlation alone.** It answers whether the track is tonal at all, which the weights cannot. Below it the answer is `VibeMusicalKeyNone`.

**The weights are fitted by Vibe's `scripts/analysis/fit-key-weights.py`**, on half of GiantSteps and half of GTZAN. They took the place of three hand-set terms: the bass chroma's vote for the tonic, the balance of the thirds, and a correction for weak patterns that leaned major. With the weights fitted, none of the three added anything. Three choices in the fit matter:

- **Both corpora.** Fitted on GiantSteps alone, GTZAN lost 2.9 points. Fitted on GTZAN alone, GiantSteps lost 4.1.
- **Half-balanced modes.** Both corpora lean minor. Left alone, the weights learned that and took 6 points off GTZAN's major keys.
- **Plain chords take a tenth of the fit.** Music never puts all its energy in a few notes. Without them, 64 of 216 bare triads came out wrong, where the old scoring read every one.

| Held out | Files | Before | After | Change, with its 95% interval |
| --- | --- | --- | --- | --- |
| GiantSteps, weighted | 313 | 64.0 | 66.4 | +2.4, −1.0 to +5.9 |
| GTZAN, weighted | 394 | 62.6 | 66.0 | +3.4, +0.2 to +6.5 |
| Both | 707 | 63.2 | 66.2 | +3.0, +0.6 to +5.3 |

The gain is in minor keys. GiantSteps' major keys went from 51.9 to 47.4, over 43 files, and GTZAN's from 68.8 to 66.5, over 164.

**The fold is at the track's own tuning.** A detuned track's notes land between the semitones, where bins weigh little or nothing. `finish` finds the spectrum's peaks, which stand 1.5 times above the median around them. `tuningCents` is the weighted circular mean of their offsets from equal temperament. It is circular because 50 cents sharp of one semitone is 50 flat of the next. At 10 cents or more, `finish` moves every semitone by that much. Nearer than that, the track is read as in tune. When the peaks don't agree, `tuningCents` is 0. The settings were chosen on half of GiantSteps, by a hash of each file's name.

Before the note weights were added, GiantSteps' held-out half played 30 cents sharp went from 52.5 to 64.4 weighted, and 30 flat from 58.6 to 62.1. At +45 it went from 19.7 to 58.3, and at −45 from 28.7 to 50.1. As released it stayed at 64.0. Near ±50 cents a track that was already off crosses into the next key, which no correction can tell.

## Cost

Both analyzers together run at roughly 6,000x realtime in Release, about a fifth of the decode Vibe feeds them from.

At 44.1 kHz, the FFT rates are about 86 1024-point transforms per second for tempo and 2.7 32768-point transforms for key. Cheaper means fewer or smaller frames. **The tempo analyzer decimates a file at 88.2 kHz or more by a power of two first.** It runs a windowed-sinc FIR through `vDSP_desamp` and carries its history across appends, since its frame and hop are in samples. At 96 kHz that halves its cost with Accuracy1 unchanged. 44.1 and 48 kHz files take no filter and no copy.

Five measured rules hold the current floor:

- **The spectral reductions go through vDSP.** A per-sample branch does not predict, and a single accumulator serializes on float-add latency.
- **Touch only the band that votes.** The key's band is a sixth of its spectrum, and every pass after the FFT runs over it alone.
- **The key folds its spectrum once, at the end.** A frame costs one dot product for its vote and one sum into the track's spectrum. The sum is in single precision, in one vDSP call. Against double precision it changed no key on 1,511 files, and a note's energy by a millionth at most.
- **A scatter becomes a run.** The phase comb is swept **a beat at a time rather than a phase at a time**. One vDSP add per beat scores every phase at once.
- **`vDSP_DFT` is not a drop-in win over `vDSP_fft_zrip`.** It takes a third off the key's 32768-point frames and *loses* on tempo's 1024-point ones. Microbenchmarks mislead here. Measure a real decode.

**Decimating for the key analyzer would not make it cheaper**, despite its 3520 Hz ceiling. Even a short FIR runs on every sample. It would cost more than the whole analyzer, which pays for its big FFT only 2.7 times a second.

**The beat grid costs about three times the tempo analyzer**, since it runs one inside it. On a 44.1 kHz FLAC it retires 403 million instructions against the tempo's 135 million, at about 1,800x realtime. A decode with the tempo and key analyzers retires about 30% more instructions with the grid riding it. Its four biquads run in two double lanes, one band in each, which took 41% off the instructions of four scalar ones. What is left is a serial chain: each sample's output feeds the next, so the filters wait on their own latency. A run at a lower rate for the low band, or float lanes, would change the grids, so either needs the corpora again. The bar's cues read the envelopes the grid already keeps, once per beat, so they cost nothing measurable: on the benchmarks, from a FLAC to a 60-minute MP3 mix, the instructions moved by under 0.01% and the time by under 0.3%, which is noise.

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

These are scored on the corpora the picker was fitted on. Held out, the same fit scored 84.4% on GiantSteps, 69.7% on GTZAN, 80.3% on Groove, 62.6% on Ballroom, 90.3% on BRID, 66.1% on GuitarSet, and 97.1% on Candombe. The key baseline is **67.5% weighted and 61.3% exact** over GiantSteps' 604 files, and 69.2% and 63.2% over the 837 GTZAN clips with a key. Half of each fitted the note weights, and `--half score` scores the other half. `validate-key.py --detune` scores it with every file played sharp or flat.

**The beat grid is scored with Vibe's `scripts/analysis/validate-beats.py`**, on the five corpora with marked beats. Of the three grids, it scores the one within 4% of the marked beats' tempo. A file with none that close is an octave miss, which is the tempo's error, not the grid's. Each file is on the beat, a quarter off, or half off, by the median distance of its marked beats from the grid's. The F-measure pairs beats within 70 ms, and keeps the first 5 s, which the field's usual score drops. The bias is the median offset of the files on the beat, marked minus grid. Groove's beats are its drummers' click, so its bias and spread are exact. The others were tapped, and good to 10 or 20 ms.

| Corpus | Files | On the beat | A quarter off | Half off | Octave or none | F-measure, mean | Bias | Spread, median | Bar right |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Groove | 375 | 80.3% | 6.4% | 8.3% | 5.1% | 0.854 | +16.0 ms | 2.7 ms | 81.1% |
| GTZAN | 998 | 76.3% | 8.2% | 4.4% | 11.1% | 0.848 | +9.8 ms | 7.4 ms | 46.6% |
| Ballroom | 698 | 73.4% | 6.6% | 4.4% | 15.6% | 0.879 | −5.4 ms | 7.5 ms | 70.9% |
| BRID | 93 | 84.9% | 10.8% | 2.2% | 2.2% | 0.797 | −3.2 ms | 12.2 ms | no bars |
| Candombe | 35 | 2.9% | 94.3% | 0% | 2.9% | 0.309 | | | |

**Candombe's performances speed up over several minutes**, and one tempo can't follow them. A grid with an anchor where the tempo bends can, and finding those is later work.

**The bar is scored only where the beat is right, and by the marked bar's length.** "Bar right" is on four-beat bars: most of a file's marked bars start on the grid's. A three-beat bar is never right, since a grid holds four: GTZAN has 27 on the beat, and Ballroom 58. `--halves` splits each corpus by a hash of each file's name. The bar's weights were fitted on the fit half, and the score half is held out. Where `barConfidence` is 0.5 or more, the line a screen shows a bar from, it is right on 85% of Groove's takes, 48% of GTZAN's, and 80% of Ballroom's, and those are 87%, 66%, and 69% of each.

| Corpus | Bar right before, fit half | Before, score half | Now, fit half | Now, score half |
| --- | --- | --- | --- | --- |
| Groove | 29.5% | 22.4% | 83.9% | 78.3% |
| GTZAN | 26.9% | 26.8% | 47.5% | 45.8% |
| Ballroom | 57.0% | 54.8% | 69.1% | 73.0% |

"Before" was the first beat where the music comes in, alone, as the grid first shipped. GTZAN's clips are cut from the middle of songs, so where the music comes in says nothing there, and the bar rests on the drums alone. On another app's bars over 62 dance tracks on the beat, the bar agrees on 57, against 55 before, and on all four bars a person checked by hand, against three.

## Measured worse: do not retry blind

For the beat grid, each scored on Groove and Ballroom:

- **The fit's first round over the whole track.** A tempo 0.15 BPM off walks most of a beat over six minutes, and the fit then follows the wrong onsets, so a long track kept most of the tempo analyzer's error. The corpora's clips are too short to show it.
- **A first round a quarter of a beat wide.** It reaches a sixteenth note, and drum grooves locked there: 38 of Groove's 375 takes sat a quarter of a beat off, against 23 at 0.15.
- **The tempo analyzer's phase and tempo as the grid, unfitted.** They are good to two hops on the middle 40 s, and drift by the tempo's error away from there. On a hand-checked track it was also half a beat off. The fit is what reaches a few ms over the whole track.
- **A line weighted by each onset's strength, with the weakest 40% left out.** This was the grid's own fit before it shared the tempo's. Over the 1,084 files of the corpora's score half, the shared fit's mean F-measure is 0.0064 higher, with a 95% interval of 0.0034 to 0.0094. Files on the beat went from 74.1% to 74.5%, which is within the noise. The choice was made on the other half.
- **Fewer rounds of the fit.** Six shorter lists were tried, down to one round over the whole track. On the corpora and on steady generated tracks they scored within the noise. On 21 generated tracks of a changing tempo, every one raised the typical drift, from 9 ms to between 12 and 16.
- **Starting the fit from the tempo's whole-track line.** Only a track over 40 s has one. On 70 generated tracks and 148 corpus files that long, not one grid changed. The first round's search already covers the difference.
- **A finer spectral flux for the onsets.** A 128-sample hop cost four times the transforms and placed beats no better than the 512-sample envelope, on 42 tracks.
- **The low band's attack as the beat's time.** It reads about 60 ms late, and its spread is wider than the high band's.
- **Folding the whole track at the tempo to find its phase**, in place of the tempo analyzer's. On 24 lossless tracks it missed by over 40 ms as often, 9 times to 8, so it buys nothing over the phase the comb already chose.
- **The bar from the low band's strength every fourth beat, or from its attack.** Against another app's bars on 73 dance tracks, they agreed 35% and 24% of the time. Calling the first beat where the music comes in the bar's first agreed 82%.
- **Letting the low band always pick beat or offbeat**, a margin of 1.0. The half-beat misses went from 29 to 53 on Groove and from 31 to 68 on Ballroom. Kicks fall off the beat in grooves and in Latin dances.
- **A rule over both bands and the tempo analyzer's offbeat, for beat or offbeat.** It weighed the low band's attacks half a beat on against on the beat, the same for the high band, and the picker's envelope half a beat on, as a logistic and as thresholds, fitted on half the corpora. Held out, the best forms cut the half-beat misses from 53 to between 38 and 44, with no more quarter-beat ones. Every one of them leans on the high band, and dance music's open hats are louder between the kicks. On 71 dance tracks, they moved one track a person had checked by hand off the beat, or two others off another app's beat. Without the high band they gained a track. A kick sounds in both bands and a hat in one, so both bands' attacks at once were tried too, and they moved the same tracks. The tempo analyzer's phase sits within 0.15 of a beat of the fit's on nearly every miss, so it says nothing the fit doesn't.
- **The bar from how much the sound changes over 4, 8, 16, or 32 beats**, in the two bands or in a 40-band spectrum. On 30-second clips each was near chance, and on dance tracks no better. Over one beat it helps, and the bar keeps it.
- **A 40-band spectrum's change, for the bar.** It gained one to three points over the two bands, and costs a spectrum the grid doesn't keep.
- **Any one cue for the bar alone.** Held out, the low band's attack was right on 62% of Groove, 53% of GTZAN, and 66% of Ballroom, but agreed with another app's bars on 34% of dance tracks, where kicks fall on every beat. Where the music comes in was right on 74%, 23%, and 54%, and agreed on 92% of the dance tracks. Together they beat both everywhere.
- **A second anchor at zero, for a first beat the fit puts just before it.** It gave the 14 grids it changed a first beat 0 to 13% short, and their half grids kept one anchor. An app that takes two anchors for a tempo change showed them as edited. Their bars were already right. The score had counted a first beat 10 ms before zero as a bar late.
- **The entrance as the first loud millisecond.** See the beat grid's entrance, above.
- **Three beats a bar.** A grid could hold one, but the check that finds about half the waltzes also calls one four-beat bar in a hundred a waltz. On dance music a wrong meter is worse than a guess, so the check only marks the bar a guess.

For tempo: a phase comb weighted across per-band onset envelopes. Five bands were tried, with edges at 150, 500, 2500, and 6000 Hz. In every band, the in-between beats of a true slow tempo carried about as much energy as those of a true fast one. Hats are not what doubles a slow track. Tuned on half of each corpus and scored on the other half, the bands gained about two GTZAN points over retuning the constants alone. That does not pay for a second envelope and its constants. Given to the learned picker as ten more features, the bands gained nothing held out.

For the wider fits: a first fit over the comb's own 40 s made 7 of 237 real tracks over 0.02 BPM worse. Their drums change partway, and a short fit read the few ms between two drums' attacks as a slope. Stopping at the first window that failed left 66% of those tracks within 0.01 BPM of the tag, against 76% when it carries on. A 25 ms tolerance let a slow ramp through, and moved 3 of 21 changing tracks off.

For a second onset function: the complex spectral difference, which also sees a note change with no rise in level, proposed candidates beside the envelope's. The candidate list then held the annotated tempo on 92.3% of Ballroom rather than 86.4%, and 91.0% of GTZAN rather than 89.1%. A plain linear-magnitude flux raised them nearly as much, to 90.1% and 90.4%, so most of the gain was a list twice as long. The picker, fitted again, did not use it. Accuracy1 held out over all seven corpora went from 72.9% to 72.9%, GiantSteps lost 0.5, and Ballroom lost 0.3. The tempos it misses are mostly in the list already. The gap is in the choice, not the candidates.

For the envelope: a 512-sample frame lost 5 points on Ballroom and 10 on BRID. A 256 hop, the one before 512, cost twice the FFTs. Against the 512 hop it scored 7.5 points better on BRID, 1.7 worse on Ballroom, and about even elsewhere.

For the picker: lowering `kMinConfidence` to 1.15 or to nothing gained 0.1 points. Weighting each corpus equally in the fit cost GiantSteps 7 points held out. Every feature times tempo gained less than the four kept. A picker with one hidden layer of 8 units scored 4 points worse held out, averaged over the corpora. A kick test gained too little. It took the power below 110 Hz per hop, and gave the picker the share of each grid's beats and half-beats where that power rises 7 dB and dips again. Held out, it gained 12 tracks of 3,212, most of them on Groove, and lost 3 on GTZAN. That does not pay for a second envelope and three thresholds.

For key: narrowing the chroma band; restricting to spectral peaks, since the run-at-a-time fold cannot express a per-bin test; log-compressing the chroma at any strength; the Krumhansl-Kessler, Temperley, and flat-diatonic profile pairs; and a vote of short windows that blocked a tonic change, which decided one answer in 1,439 files and cost 2% more instructions.

**Key, spectral whitening.** Each frame's spectrum was divided by its own envelope before the fold, over windows of half an octave to two, at full and half strength. Held out, the full division lost 10 to 12 points on GiantSteps and GTZAN, and the half lost 4 and 7. With the note weights fitted on the whitened spectra, the best setting was still 1.4 points behind the weights alone. Whitening raises the noise between the notes along with them.

**The mean offset of every bin can't measure tuning.** It never left ±7 cents over GiantSteps, even with the files played 45 cents sharp. Broadband energy sits evenly around each semitone and pulls that mean to 0. Only the peaks show the tuning.

## Tests

`Tests/audio/Analysis/` holds the tests of the three analyzers, the grid's value, the framer, and the line fit. The grid's tests feed drum tracks of kicks, clicks, snares, and hats, and check the beats to 2 ms, that every block size gives the identical grids, that loud offbeat hats leave the grid on the kick, half and double, and where the bar starts. The bar starts on the louder first kick of a bar with a backbeat, whether the track starts on the bar's first beat or one, two, or three beats in, after a pickup, and where the music comes in after silence. A waltz marks its bar a guess. `VibeBeatGridTests` pins how anchors read and the property list. The analyzers' tests feed synthesized click tracks and chords in arbitrary block sizes, so they pin the framing guarantee end to end. `AnalysisFramerMathTests` pins the framer's arithmetic at block sizes a decoder is unlikely to produce but a caller may, and at the edges of its precondition. They also check the tempo at 96 and 192 kHz, that a short or empty input finds nothing, and how genre tags written many ways move a tempo an octave. The minimal consumer finds a click track's tempo, as an app would.
