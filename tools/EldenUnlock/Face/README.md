<!-- SPDX-License-Identifier: BSD-2-Clause-Patent -->

# EldenFace on TB322FC

Build the matching daemon and plug-in with `build_elden_unlock.sh`. Build the optional worker separately using a macOS arm64 Python installation with onnxruntime 1.24.4 and the project's matching camera upstream.

```sh
bash tools/EldenUnlock/Face/build_elden_face.sh "$UPSTREAM" "$OUT/Face"
```

The script checks the downloaded model and header digests, runs a synthetic template round trip and performs blank tensor inference without opening the camera. An optional third argument supplies a local resource cache. The output includes the runtime and licenses for ONNX Runtime, YuNet and SFace. Keep the complete Face directory under the root-only EldenUnlock application support directory, owned by root with no unprivileged writes. Keep a backup of the previous plug-in and daemon. There is no change to the authorization database.

## Use and limitations

Open EldenUnlock in Applications. Set a pattern first if needed, then choose 人脸解锁 → 录入 and draw the existing pattern. Look at the front camera and turn slightly. No other person should be in frame. Remove via EldenUnlock → 人脸解锁 → 移除 and confirm with the pattern. Use the pattern or system password if the camera fails. Remove enrollment before replacing the pattern or changing the account password, then enroll again.

The worker handles front-camera frames in memory. The daemon stores the encrypted 128-float template in root-only face-v1.json bound to the current pattern slot. After pattern authentication it holds a derived key and reference in locked memory for up to 12 hours. A daemon restart or three mismatches ends that session. Removing the worker alone does not delete the template. A successful match authorizes the existing login path. By default, enrollment applies only to the login window. Face approval for supported administrator prompts and terminal sudo requests requires separate opt-in for each in EldenUnlock. Neither option enables face authentication for Keychain or FileVault.

This convenience option is vulnerable to impersonation, including recorded video and photos. Only enrollment requires a slight head turn. Unlock accepts four matching face frames without motion, making still-photo impersonation easier. There is no depth sensor or measured false acceptance rate. Do not use where strong authentication is required.
