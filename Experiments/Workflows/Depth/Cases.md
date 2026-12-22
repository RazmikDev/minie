# Results by request

Each cell shows the first run, then the reversed run, in seconds. **✓** means the outcome and plan matched, **≈** means only the outcome matched, and **×** means the outcome failed. See the [scoring rules](README.md#what-counts-as-a-pass).

## 2 hops

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `standing.member` For Emery, tell me where the membership stands, regardless of the training certificate. | × 1.63<br>× 1.65 | ✓ 1.37<br>✓ 1.57 | ✓ 4.91<br>✓ 2.04 |
| `standing.training` For Emery, tell me where the training certificate stands, regardless of the membership. | × 1.63<br>× 1.63 | ✓ 1.57<br>✓ 2.37 | ✓ 2.35<br>✓ 3.00 |
| `digest.member` Put Jess on the weekly digest list only if their membership is current. | ✓ 0.83<br>✓ 0.81 | ✓ 2.53<br>✓ 6.54 | ✓ 3.79<br>✓ 2.12 |
| `digest.training` Put Jess on the weekly digest list only if their training certificate is current. | ✓ 0.83<br>✓ 0.84 | ✓ 4.18<br>✓ 4.80 | ✓ 2.96<br>✓ 2.65 |

## 3 hops

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `credit.writer` The reviewer and writer of edition Ivory have separate subscriptions. Does the latter receive the weekly digest? | ✓ 0.96<br>✓ 0.96 | ✓ 2.84<br>✓ 5.49 | ✓ 2.20<br>✓ 3.17 |
| `credit.reviewer` The writer and reviewer of edition Ivory have separate subscriptions. Does the latter receive the weekly digest? | ✓ 0.97<br>✓ 0.95 | ✓ 3.85<br>✓ 3.95 | ✓ 2.38<br>✓ 2.91 |
| `remove.current` Provided their membership is current, take the person who assessed edition Onyx off the weekly digest list. | × 2.15<br>× 2.24 | ✓ 1.95<br>✓ 1.96 | ✓ 4.01<br>✓ 2.26 |
| `remove.lapsed` Take the reviewer of edition Onyx off the weekly digest list provided their membership is current. | ✓ 1.03<br>✓ 1.04 | ✓ 1.84<br>✓ 3.21 | ✓ 3.31<br>✓ 3.24 |

## 4 hops

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `published.writer` Lantern has a newer upload awaiting publication. For the edition most recently released to readers, put its author on the weekly digest list if that person's training certificate is current. | × 1.55<br>× 1.52 | ✓ 5.64<br>✓ 4.10 | ✓ 4.37<br>✓ 4.68 |
| `uploaded.writer` Lantern has a newer upload awaiting publication. For that pending edition, put its author on the weekly digest list if that person's training certificate is current. | ✓ 1.58<br>✓ 1.55 | ✓ 4.99<br>✓ 13.52 | ✓ 6.35<br>✓ 6.78 |
| `uploaded.reviewer` For Bellflower, consider the latest upload and the latest published edition. Use the former. Between its writer and its reviewer, subscribe the second person to the weekly digest only if their membership is current. | ✓ 1.53<br>✓ 1.55 | ✓ 5.98<br>✓ 6.52 | ✓ 5.93<br>✓ 7.94 |
| `published.reviewer` For Bellflower, consider the latest published edition and the latest upload. Use the former. Between its writer and its reviewer, subscribe the second person to the weekly digest only if their membership is current. | ✓ 1.53<br>✓ 1.59 | ✓ 4.76<br>✓ 8.59 | ✓ 6.72<br>✓ 5.08 |

## 2 steps

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `size` How big is jet in MB? | ✓ 0.79<br>✓ 0.82 | ✓ 3.45<br>✓ 2.70 | ✓ 4.58<br>✓ 3.50 |
| `legacy` Which artifact was uploaded longest ago? | × 0.92<br>× 0.88 | ✓ 1.69<br>✓ 4.42 | ✓ 5.31<br>✓ 3.75 |
| `backup` How many artifacts lack a backup? | × 4.74<br>× 4.74 | ✓ 2.41<br>✓ 3.55 | ✓ 4.77<br>✓ 3.28 |
| `sum` Add up the downloads of all patches. | × 2.78<br>× 3.01 | ✓ 1.14<br>✓ 2.11 | ✓ 2.91<br>✓ 3.59 |
| `retain` Pin moss. | ✓ 0.74<br>✓ 0.76 | ✓ 2.72<br>✓ 3.66 | ✓ 4.30<br>✓ 3.12 |
| `release` Remove the pin on ivy. | × 1.14<br>× 0.90 | ✓ 2.65<br>✓ 4.26 | ✓ 6.28<br>✓ 7.15 |

## 3 steps

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `exclude` How many artifacts outside the stable channel are pinned? | × 3.91<br>× 4.20 | ✓ 1.51<br>✓ 2.91 | ✓ 2.08<br>✓ 3.37 |
| `young` Show the age in days of the largest beta artifact. | ≈ 0.86<br>≈ 0.87 | ✓ 1.28<br>✓ 2.83 | ✓ 4.00<br>✓ 5.32 |
| `band` Give me the combined size in MB of artifacts over 150 MB but no larger than 220 MB. | × 7.23<br>× 7.17 | ✓ 2.68<br>✓ 3.64 | ✓ 6.32<br>✓ 4.12 |
| `popular` Which are the 2 most downloaded nightly artifacts? | × 5.29<br>× 5.23 | ✓ 2.39<br>✓ 3.19 | ✓ 6.03<br>✓ 4.87 |
| `pin-good` Pin birch if it has a verified backup. | × 0.84<br>× 0.85 | ✓ 2.86<br>✓ 3.98 | ✓ 6.24<br>✓ 6.13 |
| `pin-missing` Pin knoll if it has a verified backup. | × 0.91<br>× 0.93 | ✓ 2.49<br>✓ 4.39 | ✓ 9.23<br>✓ 5.38 |

## 4 steps

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `new-patch` Show the download count of the newest patch outside the nightly channel. | × 0.93<br>× 0.92 | ✓ 3.64<br>✓ 5.64 | ✓ 5.64<br>✓ 6.24 |
| `narrow` Among the 4 largest artifacts with a verified backup, which was uploaded most recently? | × 5.63<br>× 5.65 | ✓ 5.04<br>✓ 6.32 | ✓ 9.26<br>✓ 7.39 |
| `inverse` Among the 4 newest artifacts with verified backups, which is largest? | × 5.95<br>× 6.02 | ✓ 2.96<br>✓ 5.27 | ✓ 11.51<br>✓ 8.90 |
| `window` Total downloads for stable artifacts uploaded at least 30 days ago but less than 60 days ago. | × 7.72<br>× 7.61 | ✓ 3.61<br>✓ 4.12 | ✓ 8.01<br>✓ 5.45 |
| `first` Pin the smallest unpinned patch. | ✓ 1.24<br>✓ 1.04 | ✓ 2.14<br>✓ 3.32 | ✓ 5.31<br>✓ 6.06 |
| `hold` Unpin harbor only if its backup is verified and its age is below 60 days. | × 6.04<br>× 6.06 | ✓ 2.63<br>✓ 4.44 | ✓ 8.57<br>✓ 7.73 |

## 6 steps

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `shortlist` What is the combined size of the 2 oldest among the 4 most downloaded stable bundles with verified backups? | × 6.55<br>× 6.53 | ✓ 6.43<br>✓ 7.52 | ✓ 11.90<br>✓ 10.89 |
| `swap` What is the combined size of the 2 most downloaded among the 4 oldest stable bundles with verified backups? | × 6.60<br>× 6.46 | ✓ 7.47<br>✓ 10.07 | ✓ 12.67<br>✓ 10.50 |
| `ignore` Exclude patches and nightly builds. For artifacts under 300 MB that lack a verified backup, what is the download count of the newest one? | × 2.92<br>× 2.90 | ✓ 6.18<br>✓ 11.12 | ✓ 11.92<br>✓ 10.19 |
| `inside` From artifacts that are at least 30 days old and no more than 60 days old, keep only stable bundles. Which are the 3 smallest? | × 8.23<br>× 8.65 | ✓ 3.66<br>✓ 8.34 | ✓ 12.41<br>✓ 10.84 |
| `tie` Pin the newest unpinned bundle that is at least 30 days old and at most 200 MB. | × 1.84<br>× 1.81 | ✓ 9.19<br>✓ 12.24 | ✓ 10.17<br>✓ 9.86 |
| `boundary` From unpinned bundles aged more than 30 days and no larger than 200 MB, pin the newest. | × 1.81<br>× 1.81 | × 34.10<br>✓ 11.29 | ✓ 14.77<br>✓ 9.96 |

## 8 steps

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `outer` For stable, unpinned bundles with verified backups, give the size of the oldest of the 2 most downloaded among the 5 smallest. | × 6.46<br>× 6.36 | ✓ 8.13<br>✓ 10.01 | ✓ 11.60<br>✓ 9.33 |
| `inner` For stable, unpinned bundles with verified backups, give the size of the oldest of the 2 smallest among the 5 most downloaded. | × 1.65<br>× 1.70 | ✓ 5.18<br>✓ 8.64 | ✓ 15.88<br>✓ 10.85 |
| `double` Exclude nightly builds and symbols. Use unpinned artifacts with verified backups aged at least 30 days. From the 5 oldest of those, total the downloads of the 3 smallest. | × 2.05<br>× 2.05 | ✓ 9.11<br>✓ 11.97 | ✓ 13.73<br>✓ 11.31 |
| `limits` Which 2 have the most downloads among the 4 newest stable bundles with verified backups, strictly larger than 150 MB but at most 300 MB? | × 9.99<br>× 9.96 | ✓ 11.42<br>✓ 13.92 | ✓ 15.13<br>✓ 11.77 |
| `keep` Consider unpinned bundles outside the nightly channel with a verified backup. Pin the smallest of the 2 most downloaded among the 5 oldest eligible artifacts. | × 1.55<br>× 1.60 | ✓ 7.60<br>✓ 10.70 | ✓ 17.42<br>✓ 17.19 |
| `refuse` Unpin harbor only if it is a stable bundle with a verified backup, at least 60 days old, no smaller than 320 MB and downloaded more than 290 times. | ≈ 2.11<br>≈ 2.14 | ✓ 4.27<br>✓ 11.61 | ✓ 15.06<br>✓ 8.67 |

## 9 steps

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `outer-9` For stable, unpinned bundles over 20 days old with verified backups, give the size of the oldest of the 2 most downloaded among the 5 smallest. | × 7.84<br>× 7.82 | × 25.74<br>✓ 23.43 | × 50.68<br>× 31.61 |
| `inner-9` For stable, unpinned bundles with verified backups and a size of at least 150 MB, give the size of the oldest of the 2 smallest among the 5 most downloaded. | × 1.94<br>× 1.93 | × 32.78<br>× 36.92 | × 54.54<br>× 50.59 |
| `double-9` Exclude nightly builds and symbols. Use unpinned artifacts with verified backups, at least 30 days old and with fewer than 500 downloads. From the 5 oldest of those, total the downloads of the 3 smallest. | × 5.94<br>× 5.93 | × 25.17<br>× 37.52 | × 61.57<br>× 50.86 |
| `limits-9` Which 2 have the most downloads among the 4 newest unpinned stable bundles with verified backups, strictly larger than 150 MB but at most 300 MB? | × 2.19<br>× 2.35 | × 74.00<br>× 41.05 | × 64.27<br>× 38.63 |
| `keep-9` Consider unpinned bundles outside the nightly channel with a verified backup and fewer than 500 downloads. Pin the smallest of the 2 most downloaded among the 5 oldest eligible artifacts. | × 7.43<br>× 7.35 | × 26.85<br>✓ 18.68 | × 118.93<br>× 71.82 |
| `refuse-9` Unpin harbor only if it is a stable bundle with a verified backup, at least 60 but less than 90 days old, no smaller than 320 MB and downloaded more than 290 times. | × 6.38<br>× 6.40 | × 27.67<br>× 82.70 | × 54.85<br>× 44.29 |

## Nine slots, one exploratory pass

| Request | Apple | GPT-OSS 20B | GPT-OSS 120B |
|---|---|---|---|
| `outer-9` For stable, unpinned bundles over 20 days old with verified backups, give the size of the oldest of the 2 most downloaded among the 5 smallest. | × 7.82 | × 32.00 | ✓ 15.50 |
| `inner-9` For stable, unpinned bundles with verified backups and a size of at least 150 MB, give the size of the oldest of the 2 smallest among the 5 most downloaded. | × 8.02 | ✓ 10.37 | ✓ 15.95 |
| `double-9` Exclude nightly builds and symbols. Use unpinned artifacts with verified backups, at least 30 days old and with fewer than 500 downloads. From the 5 oldest of those, total the downloads of the 3 smallest. | × 2.30 | ✓ 10.96 | × 18.11 |
| `limits-9` Which 2 have the most downloads among the 4 newest unpinned stable bundles with verified backups, strictly larger than 150 MB but at most 300 MB? | × 2.31 | ✓ 15.24 | ✓ 23.03 |
| `keep-9` Consider unpinned bundles outside the nightly channel with a verified backup and fewer than 500 downloads. Pin the smallest of the 2 most downloaded among the 5 oldest eligible artifacts. | × 7.35 | ✓ 8.88 | ✓ 15.95 |
| `refuse-9` Unpin harbor only if it is a stable bundle with a verified backup, at least 60 but less than 90 days old, no smaller than 320 MB and downloaded more than 290 times. | ≈ 2.67 | ✓ 8.07 | ✓ 7.88 |
