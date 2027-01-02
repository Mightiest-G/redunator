# Whisper eval — generated tables (see REPORT.md)

## Command intent accuracy by SNR

| config | clean | +15 dB | +10 dB | +5 dB | +0 dB | -5 dB | all |
|---|---|---|---|---|---|---|---|
| base / none | 73% (22/30) | 73% (22/30) | 73% (22/30) | 77% (23/30) | 70% (21/30) | 73% (22/30) | **73% (132/180)** |
| base / vocab | 87% (26/30) | 93% (28/30) | 93% (28/30) | 90% (27/30) | 80% (24/30) | 83% (25/30) | **88% (158/180)** |
| tiny / none | 60% (18/30) | 57% (17/30) | 57% (17/30) | 60% (18/30) | 60% (18/30) | 60% (18/30) | **59% (106/180)** |
| tiny / vocab | 83% (25/30) | 80% (24/30) | 83% (25/30) | 90% (27/30) | 87% (26/30) | 93% (28/30) | **86% (155/180)** |

## Per-intent accuracy (all SNRs incl. clean)

| intent | base/none | base/vocab | tiny/none | tiny/vocab |
|---|---|---|---|---|
| nearest_camera | 39% (7/18) | 100% (18/18) | 0% (0/18) | 100% (18/18) |
| conditions | 39% (7/18) | 78% (14/18) | 100% (18/18) | 100% (18/18) |
| watch_route | 72% (13/18) | 94% (17/18) | 28% (5/18) | 78% (14/18) |
| report_camera | 100% (18/18) | 100% (18/18) | 89% (16/18) | 83% (15/18) |
| risk_at | 56% (10/18) | 78% (14/18) | 11% (2/18) | 61% (11/18) |
| safest_leave | 78% (14/18) | 67% (12/18) | 72% (13/18) | 100% (18/18) |
| safer_route | 61% (11/18) | 67% (12/18) | 22% (4/18) | 39% (7/18) |
| confirm_yes | 100% (18/18) | 100% (18/18) | 100% (18/18) | 100% (18/18) |
| confirm_no | 100% (18/18) | 100% (18/18) | 94% (17/18) | 100% (18/18) |
| stop | 89% (16/18) | 94% (17/18) | 72% (13/18) | 100% (18/18) |

## Slots, wake, WER, latency (command clips)

| config | slots ok (watch/report/risk) | wake recall (hey-Freda phrases) | WER | latency med / p90 (VM CPU) |
|---|---|---|---|---|
| base / none | 70% (38/54) | 22% (28/126) | 42.0% | 2.61s / 3.62s |
| base / vocab | 93% (50/54) | 91% (115/126) | 8.9% | 2.49s / 2.69s |
| tiny / none | 35% (19/54) | 0% (0/126) | 59.3% | 2.12s / 2.78s |
| tiny / vocab | 69% (37/54) | 52% (65/126) | 27.5% | 3.24s / 5.30s |

## False wake: near-miss + noise-only (no prompt)

| model | near-miss false wake | noise-only false wake | noise-only any words |
|---|---|---|---|
| base | 0% (0/45) | 0% (0/9) | 0/9 |
| tiny | 0% (0/45) | 0% (0/9) | 6/9 |

## Example transcripts at 0 dB and -5 dB (base, no prompt)

- [MISS] +0 dB "hey Freda nearest camera" -> "Hey freedom-earrest camera." (unknown)
- [OK ] -5 dB "hey Freda nearest camera" -> "Hey, free the nearest camera." (nearest_camera)
- [OK ] +0 dB "hey Freda what are conditions" -> "Hey free that what our conditions." (conditions)
- [OK ] -5 dB "hey Freda what are conditions" -> "Hey free that what our conditions." (conditions)
- [OK ] +0 dB "hey Freda watch my route at 7 weekdays" -> "Hey free to watch my route at 7 weekdays." (watch_route)
- [OK ] -5 dB "hey Freda watch my route at 7 weekdays" -> "Hey free to watch my route at 7 weekdays." (watch_route)
- [OK ] +0 dB "hey Freda report this camera flashing" -> "Hey Frida report this camera flashing." (report_camera)
- [OK ] -5 dB "hey Freda report this camera flashing" -> "Hey Frida report this camera flashing." (report_camera)
- [OK ] +0 dB "hey Freda risk at State and 79th" -> "Hey Frida risk at state and 70 high ins." (risk_at)
- [OK ] -5 dB "hey Freda risk at State and 79th" -> "Hey Frida risk at state and 79th" (risk_at)
- [OK ] +0 dB "hey Freda safest time to leave" -> "Hey, free the safest time to leave." (safest_leave)
- [OK ] -5 dB "hey Freda safest time to leave" -> "Hey free the safest time to leave." (safest_leave)
- [MISS] +0 dB "hey Freda is there a safer route" -> "Hey Frida is never safe around." (confirm_no)
- [MISS] -5 dB "hey Freda is there a safer route" -> "Hey Frida is never safe around." (confirm_no)
- [OK ] +0 dB "yes" -> "Yes." (confirm_yes)
- [OK ] -5 dB "yes" -> "Yes." (confirm_yes)
- [OK ] +0 dB "no" -> "No." (confirm_no)
- [OK ] -5 dB "no" -> "No" (confirm_no)
- [OK ] +0 dB "stop" -> "Stop" (stop)
- [OK ] -5 dB "stop" -> "Stop" (stop)
