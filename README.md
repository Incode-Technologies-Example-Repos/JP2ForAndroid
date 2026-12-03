# Incode JP2 for Android
---------------------------
An open-source JPEG-2000 image encoder/decoder for Android based on [OpenJPEG](http://www.openjpeg.org/) v2.5.4.

This fork starts from [Thales JP2ForAndroid 1.1.0](https://github.com/ThalesGroup/JP2ForAndroid/tree/1.1.0), commit `8ad43abb5d8e2caf2147162d3bfe5569581b5d1f`.
It uses the Java package `com.incode.jp2` and the native library `libincode-openjpeg.so`.
The native library exports only its JNI entry points and preserves 16 KB page alignment on all four Android ABIs.

## Build the Incode artifact

Use JDK 17, Android SDK 36, NDK `23.2.8568313`, and CMake `3.22.1`.
The library supports Android API 16 and later. The test app uses API 23 and later.

```sh
./gradlew :jp2-android:assembleRelease
./gradlew :jp2-android:publishReleasePublicationToStagingRepository
```

The release AAR is `library/build/outputs/aar/jp2-android-release.aar`.
It contains both full BSD notices under `assets/incode-jp2/`.
The sources JAR contains them under `META-INF/licenses/incode-jp2/`.
The build copies the original license files without modifying their contents.
The second command creates a local Maven repository under `build/staging-repo`. It does not upload artifacts.

## Build with GitHub Actions

The **Build decoder AAR** workflow runs on pushes and pull requests.
It uses the same Java, Android SDK, NDK, and CMake versions as the local build.
It builds the release AAR, runs Android lint, and creates the Maven staging repository.

Open the workflow run in the repository's **Actions** tab.
Download `jp2-android-<commit>` from **Artifacts**.
The download contains the AAR, Maven metadata, sources JAR, SHA-256 checksum, and source commit.
After the workflow reaches the default branch, **Run workflow** also starts it manually.
If Actions is disabled for the fork, a repository administrator must enable it first.

The workflow needs no Maven credentials. It uploads build results to GitHub Actions only.
It does not publish to Nexus or GitHub Packages. Native device tests run separately with the commands below.
To publish a downloaded build, use its `build/staging-repo` directory with the publication commands below.
Published versions are immutable. If a rebuilt artifact has different bytes, publish it with a new version.

## Publish locally

Store these credentials in `~/.gradle/gradle.properties` or environment variables with the same names:

| Repository | Username key | Password key |
| --- | --- | --- |
| Nexus | `nexus_username` | `nexus_password` |
| GitHub Packages | `github_username` | `github_pat` |

The GitHub token needs `write:packages` scope and write access to `Incode-Technologies-Example-Repos/android-omni-packages`.
Keep credential values outside this repository.

Install GitHub CLI (`gh`) and authenticate it with **Contents: write** access to
`Incode-Technologies-Example-Repos/JP2ForAndroid`. Maven credentials alone do not grant this access.
The uploader uses one shared GitHub reference, `refs/tags/jp2-publication-lock`, for every
machine, checkout, version, and Maven destination. Creating the reference admits one publisher;
other publishers fail before uploading anything and can retry after the first finishes.
The lock covers the version-file checks and uploads, metadata read/merge/write, checksums,
and verification. It never expires or gets taken over automatically.
Metadata ordering uses Maven's `ComparableVersion` through the existing Gradle wrapper and Java 17.
The isolated helper resolves `org.apache.maven:maven-artifact:3.9.11` from Maven Central on first use;
it adds no dependency to the decoder AAR. Retrying an older staging directory preserves the newest
`latest` and non-snapshot `release` pointers across the complete merged version list.

All JP2 publishers, including future CI publishers, must use this uploader. Older copies of
the script and direct Gradle/curl publication do not participate in the lock and are unsupported.
The existing GitHub Actions build workflow still only builds and stages files.

Create the staging repository with the command above.
For a new version, first run `./gradlew clean` to remove earlier staged versions.
Set `JP2_NEXUS_URL` to the internal Maven releases repository URL.
Run one command with both destinations:

```sh
bash scripts/uploadStagedRepo.sh build/staging-repo \
  "$JP2_NEXUS_URL" nexus_username nexus_password \
  https://maven.pkg.github.com/incode-technologies-example-repos/android-omni-packages github_username github_pat
```

The command copies the staged files once, then acquires the shared lock.
It checks both repositories for conflicting version files before it uploads any file.
It then records the complete file set and SHA-256 hashes in a permanent
`jp2-release-manifest-*` GitHub tag. A retry must match this record, including files
that were not uploaded before an interruption. Publish from a commit already pushed to GitHub.
The lock covers both uploads, metadata updates, and checksum verification.
Version files must match byte for byte. Registries may regenerate Maven metadata;
the uploader checks its identity, version list and pointers, and checksums of the served XML.
Single-repository commands are rejected. A failure stops the entire command.

For a read-only preflight, add `--check-only` to the same command.
This preflight does not reserve a version. Publication repeats both checks while it holds the lock.
All uploads are immutable. `--immutable` remains an optional compatibility flag.
If publication stops partway, keep the original staged files and follow the recovery procedure below.
After recovery, rerun the same two-destination command. Existing identical files are skipped.
An interrupted release can be incomplete, but another build cannot fill its missing files with different bytes.
The scripts use the staged-file publication process from the Incode Android SDK.
Local publication does not require Bitrise.

### Recover an interrupted publication

Normal completion and failures without an uncertain PUT release only the current publisher's lock.
A failed or interrupted PUT retains the lock because the server can still commit after the client
has stopped waiting. PUT requests are never automatically retried. Forced termination or a GitHub
outage can also leave a lock. Do not remove a live lock or assume a disconnected client cancels a write.
First stop **all** JP2 publishers. For an uncertain PUT, have the repository operator confirm that
all accepted writes have completed or been cancelled server-side. If this cannot be confirmed, keep
the lock. Only then inspect and remove this publication lock and retry with the original staged files:

```sh
gh api repos/Incode-Technologies-Example-Repos/JP2ForAndroid/git/ref/tags/jp2-publication-lock --jq '.object.sha'
gh api --method DELETE repos/Incode-Technologies-Example-Repos/JP2ForAndroid/git/refs/tags/jp2-publication-lock
```

Never remove a `jp2-release-manifest-*` tag during recovery. It permanently binds a version
to its original files; a changed file set requires a new version.
The build workflow ignores publication-lock and release-manifest tags. They are not release tags.

### Test publication changes

```sh
python3 -m unittest discover -s scripts/tests -v
```

Use Java 17, as for the AAR build. The Gradle wrapper resolves the Maven comparator if not cached.
These tests use local mock Maven and GitHub services. They cover concurrent publishers, metadata
preservation, Maven version ordering, older-version retries, staging paths with spaces, failed uploads, delayed server commits, interrupted PUTs, and lock recovery.
They do not publish to a real repository.

## Native tests

Connect an Android device or start an emulator, then run the existing codec tests:

```sh
./gradlew :jp2-android:connectedDebugAndroidTest
./gradlew :testapp:connectedDebugAndroidTest
```

The test app also contains keiji 1.0.5 to exercise coexistence with a real second decoder.
That dependency does not ship in the release AAR or its Maven metadata.
Run the coexistence test in separate processes for each library load order:

```sh
./gradlew :testapp:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=com.incode.jp2.test.TestDecoderCoexistence#testBothDecodersPreservePixels -Pandroid.testInstrumentationRunnerArguments.decoderLoadOrder=incodeFirst
./gradlew :testapp:connectedDebugAndroidTest -Pandroid.testInstrumentationRunnerArguments.class=com.incode.jp2.test.TestDecoderCoexistence#testBothDecodersPreservePixels -Pandroid.testInstrumentationRunnerArguments.decoderLoadOrder=originalFirst
```

To test the release AAR as a Maven dependency, first create the local Maven repository with the publication command above.
Then add `-PcodecFromStaging=true` to either test app command.

Local verification on 2026-10-23 passed all 26 upstream codec tests and both coexistence tests on ARM64 emulators:

- Android 14 with 4 KB pages.
- Android 15 with 16 KB pages.

The staged release AAR passed both decoder loading orders on both emulators.
ELF alignment passed for all four ABIs, and the test app APK passed `zipalign -c -P 16 4`.
SDK integration tests passed with synthetic JP2, raw J2K, and JPEG portraits on a 16 KB emulator.
API 23 runtime tests and protected SDK release tests remain pending.

## Set up
Add dependency to your `build.gradle`:
```groovy
implementation 'com.incode.sdk:jp2-android:1.1.0-incode.2'
```

## Basic Usage
Decoding an image:
```java
import com.incode.jp2.JP2Decoder;

Bitmap bmp = new JP2Decoder(jp2data).decode();
imgView.setImageBitmap(bmp);
```
Encoding an image:
```java
import com.incode.jp2.JP2Encoder;

Bitmap bmp = ...;
//lossless encode
byte[] jp2data = new JP2Encoder(bmp).encode();
//lossy encode (target PSNR = 50dB)
byte[] jp2data = new JP2Encoder(bmp)
                     .setVisualQuality(50)
                     .encode();
```

## Advanced Usage
### Multiple Resolutions
A single JPEG-2000 image can contain multiple resolutions.
The final resolution is always equal to `<image_width> x <image_height>`; each
additional resolution reduces the width and height by the factor of two. If you 
don't need the full resolution, you can save memory and decoding time by
decoding at a lower resolution.

#### Encoding
Default number of resolutions is 6, but you can specify your own value:
```java
byte[] jp2data = new JP2Encoder(bmp)
                     .setNumResolutions(3)
                     .encode();
```
The number of resolutions must be between 1 and 32 and both image width and height
must be greater or equal to `2^(numResolutions - 1)`.

#### Decoding
You can obtain the number of resolutions (as well as some other information 
about the image) by calling the `readHeader()` method:
```java
Header header = new JP2Decoder(jp2data).readHeader();
int numResolutions = header.numResolutions;
```
If you don't need the full resolution image, you can skip one or more
resolutions during the decoding process.
```java
Bitmap reducedBmp = new JP2Decoder(jp2data)
                        .setSkipResolutions(2)
                        .decode();
```



### Multiple Quality Layers
Multiple layers can be encoded in a JPEG-2000 image, each having a different
visual quality. If you don't need maximum visual quality, you can save 
decoding time by skipping the higher-quality layers.


#### Encoding
Quality layers can be specified in two ways: as a list of compression ratios 
or visual qualities. The **compression ratios** are specified as factors of compression, 
i.e. 20 means the size will be 20 times less than the raw uncompressed size. 
Compression ratio 1 means lossless compression. Example:
```java
byte[] jp2data = new JP2Encoder(bmp)
                     //specify 3 quality layers with compression ratios 1:50, 1:20, and lossless.
                     .setCompressionRatio(50, 10, 1)
                     .encode();
```

**Visual quality** is specified as [PSNR](https://en.wikipedia.org/wiki/Peak_signal-to-noise_ratio) 
values in dB. Usable values are roughly between 20 (very
aggressive compression) and 70 (almost lossless). Special value 0 indicates
lossless compression. Example:
```java
byte[] jp2data = new JP2Encoder(bmp)
                     //specify 3 quality layers with PSNR 30dB, 50dB, and lossless.
                     .setVisualQuality(30, 50, 0)
                     .encode();
```

`setCompressionRatio()` and `setVisualQuality()` can not be used at the same time.


#### Decoding
You can obtain the number of available quality layers by calling 
the `readHeader()` method:
```java
Header header = new JP2Decoder(jp2data).readHeader();
int numQualityLayers = header.numQualityLayers;
```

If you don't need a maximum quality image, you can trade some visual quality 
for a shorter decoding time by not decoding all the quality layers.
```java
Bitmap lowQualityBmp = new JP2Decoder(jp2data)
                           .setLayersToDecode(2)
                           .decode();
```

### Decoding Area
If you don't want to decode the whole image, you can set the decoding area to only decode a part of it.

You can obtain the dimensions of the image by calling the `readHeader()` method:
```java
Header header = new JP2Decoder(jp2data).readHeader();
int imgWidth = header.width;
int imgHeight = header.height;
```

Then you can set the area to be decoded.
```java
Bitmap topLeftQuarterBmp = new JP2Decoder(jp2data)
                               .setDecodingArea(Rect(0,0,imgWidth/2,imgHeight/2))
                               .decode();
```


### File Format
`JP2Encoder` supports two output formats:
* JP2 - standard JPEG-2000 file format (encapsulating a JPEG-2000 codestream)
* J2K - unencapsulated JPEG-2000 codestream

JP2 is the default output format, but it can be changed:
```java
byte[] j2kdata = new JP2Encoder(bmp)
                     .setOutputFormat(FORMAT_J2K)
                     .encode();
```

[High-Throughput JPEG-2000](https://jpeg.org/jpeg2000/htj2k.html) (or HTJ2K) is supported for decoding only.
