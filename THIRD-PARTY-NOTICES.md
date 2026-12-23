# Third-party notices

Den is MIT licensed (see [LICENSE](LICENSE)). It includes or links the software below. The full licence text of
each one is in [App/Shared/Licences](App/Shared/Licences), which the app bundles and shows under Settings ›
Licences on tvOS and iOS.

| Component | Version | Licence | How it ships | Text |
|---|---|---|---|---|
| FFmpeg (libavcodec, libavformat, libavutil, libswresample, libswscale, libavfilter) | n8.1.3, via FFmpegBuild 3.10.1 | LGPL-2.1-or-later | dynamic frameworks in `Frameworks/` | [ffmpeg.txt](App/Shared/Licences/ffmpeg.txt) |
| AetherEngine | 7.49.0 | LGPL-3.0 with the Apple Store / DRM exception | linked statically | [aetherengine.txt](App/Shared/Licences/aetherengine.txt) |
| dav1d | 1.5.4, in FFmpegBuild | BSD-2-Clause | dynamic framework | [dav1d.txt](App/Shared/Licences/dav1d.txt) |
| zimg | 3.0.6, in FFmpegBuild | WTFPL | dynamic framework | [zimg.txt](App/Shared/Licences/zimg.txt) |
| libzvbi | 0.2.46, in FFmpegBuild | LGPL-2.0-or-later (as 2.1); `ure.c` MIT | dynamic framework | [libzvbi.txt](App/Shared/Licences/libzvbi.txt) |
| LibDovi (libdovi / `dolby_vision`) | 2.1.0 | MIT | linked statically | [libdovi.txt](App/Shared/Licences/libdovi.txt) |
| Nuke | 12.9.0 | MIT | linked statically | [nuke.txt](App/Shared/Licences/nuke.txt) |
| SMBClient | 0.3.1 | MIT | linked statically | [smbclient.txt](App/Shared/Licences/smbclient.txt) |
| swift-sodium, with libsodium | 0.12.0 | ISC | linked statically | [swift-sodium.txt](App/Shared/Licences/swift-sodium.txt) |
| den-core (`Vendor/DenCore`) | 0.1.0 | MIT | prebuilt static library | [den-core.txt](App/Shared/Licences/den-core.txt) |
| Rust crates compiled into den-core | see list | MIT / Apache-2.0 (used under MIT), BSD-3-Clause, MPL-2.0 (uniffi), Unicode-3.0 | inside den-core's static library | [den-core-crates.txt](App/Shared/Licences/den-core-crates.txt) |

## LGPL components

FFmpeg is built without `--enable-gpl`, `--enable-version3` or `--enable-nonfree` and embedded as dynamic frameworks,
which you may replace with your own build where your platform permits. The sources of the exact builds:

- FFmpegBuild 3.10.1 (FFmpeg n8.1.3 and its local patches, dav1d, zimg, libzvbi):
  https://github.com/superuser404notfound/FFmpegBuild/tree/3.10.1
- AetherEngine 7.49.0: https://github.com/superuser404notfound/AetherEngine/tree/7.49.0

Den does not modify either.

## TMDB

This product uses TMDB and the TMDB APIs but is not endorsed, certified, or otherwise approved by TMDB. The TMDB logos
(`App/Den/Resources/brand/tmdb-*.svg` and the `TMDBLogo` image sets) are trademarks of TMDB, used to identify the source
of the data, and are **not** covered by Den's MIT licence. Where-to-watch data is provided by JustWatch.

## Regenerating the Rust crate list

`den-core-crates.txt` lists the runtime (non-proc-macro) dependencies of den-core's native binding at the commit
recorded in `Vendor/DenCore/SOURCE.json`, from
`cargo tree -e normal,no-proc-macro --target aarch64-apple-tvos` in den-core. Update it when the vendored den-core
changes its dependencies.
