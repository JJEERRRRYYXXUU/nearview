# Nearview Host for Windows

Share one display with one trusted viewer from an attended Windows 10 or 11 x64 desktop. Use a standard user account, a local unlocked session, a current graphics driver with DXGI Desktop Duplication and OpenGL support, and Windows Media Foundation. Windows N installations may need the Media Feature Pack. There is no system service, login item or elevated helper.

## Install and pair

1. Download `NearviewHost-Windows-v0.5.0.zip` and `SHA256SUMS.txt` from [Nearview v0.5.0](https://github.com/JJEERRRRYYXXUU/nearview/releases/tag/v0.5.0). Compare `Get-FileHash -Algorithm SHA256 .\NearviewHost-Windows-v0.5.0.zip` with the ZIP entry in the checksum list. Extract the archive to a new folder.
2. Open `nearview-host-windows.exe`. The executable is unsigned. If policy blocks it, review and build the source or ask the device administrator. Keep SmartScreen and firewall protection enabled. Allow only the network profile you intend to use.
3. Check the preview. **Allow display switching** and **Share audio** are off initially. Audio includes other applications playing through the default output. You can turn it off during a share. Stop and start a new share to enable it again. Close sensitive windows and silence notifications. Choose the connection policy before pairing.
4. Click **+ Pair Device**. Scan with Nearview on a phone or tablet, or use **Copy Code** and **Paste Code** over a trusted channel. Each invitation works once for two minutes. Compare both fingerprints on the two devices. Approve only the expected device. Clear any copied invitation from clipboard history. Repeat to add other viewers.
5. Choose **Start Sharing** and select **Connect** under **Saved Computers** on the viewer. The first connection starts in **View Only**. To permit input for this viewer, choose **Control → Allow Control** at the PC. The viewer can pause and resume within the grant. Use **View Only** to revoke it or **Stop** to end the share.
6. The floating red button and tray menu keep **Stop Sharing** available. The tray also offers **Open Host**, **View Only** and **Pair Device**. Closing the application ends the share. **Verify ID** compares a saved identity. **Remove** disconnects that viewer and erases its trust after confirmation.

## Connections

**Anywhere** tries authenticated direct QUIC and permits encrypted relaying. **Relay Settings → Custom Relays** accepts one HTTPS origin per line. Test the list before pairing. Use the same policy at both ends and pair again after a relay change. See the [relay guide](../../docs/SELF_HOSTING_RELAY.md).

**Local Wi-Fi** binds the host to one private IPv4 address on the selected subnet. Both ends must have a working local route, including UDP port 48515. Windows uses a fixed port below its default dynamic range for both sharing and enrollment. If it is unavailable, check the local application and firewall policy before retrying. Never open a router port. Check the adapter when more than one is present. Guest client isolation can prevent a connection. Optional **Show in Nearby Computers** advertises a private address and platform on that interface during sharing. Discovery never grants access. Windows uses the QR or paste invitation for enrollment. A legacy manual address alone cannot pair it.

## Safety and limits

- The Windows profile protects its host identity and paired viewers using current-user DPAPI in `%LOCALAPPDATA%\Nearview\host.bin`. Keep the file private. Copying the portable application to another PC does not transfer trust. A lost identity requires fresh pairing. Never delete this file to update the application.
- Control can affect applications beyond the selected display. Grant it only to trusted viewers. Stop, disconnect, revocation, a failed challenge and desktop loss disarm input. The host releases held actions and retries refused releases before another grant. Windows can block injection across privilege or secure-desktop boundaries. Never approve a security prompt on behalf of a remote user.
- Locking, switching desktop, unplugging a display or changing display mode may end sharing. Return to the ordinary desktop, check the updated preview and start a new share. Protected video can appear black. If audio capture is unavailable, continue with video and check the default playback device before restarting.
- This host implements the current iroh display protocol. It does not offer an unattended listener, file transfer, clipboard sync, window capture or the older manual Apple LAN transport. The `SECURITY.md` file in the archive describes the wider threat model.

## Build from a checkout

Install the stable x64 MSVC Rust toolchain, Visual Studio C++ build tools with the Windows SDK, and Python 3. From the repository root in PowerShell run

```powershell
python -B Scripts/audit-windows-licenses.py
Set-Location Apps/WindowsHost
cargo fmt --all -- --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked --all-targets
cargo build --locked --release --bin nearview-host-windows
.\target\release\nearview-host-windows.exe
```

The [Windows build workflow](https://github.com/JJEERRRRYYXXUU/nearview/actions/workflows/windows-host.yml?query=branch%3Amain) uses the static C runtime, collects license texts and checks the native x64 GUI ZIP. The [inventory](../../docs/WINDOWS_LICENSES.md) includes build tools and alternate targets. No browser runtime is required.

## Hardware acceptance

Use a harmless test display with an ordinary text editor. Verify portrait and mixed-DPI screens, negative desktop origins, pointer position after switching, first frame, moving detail, codec and route status, stereo sound and the off switch. Compare direct and relayed playback. Test each vendor encoder on its own hardware.

With two paired devices, hold a drag and Alt+Tab on the first. Test View Only, Stop, abrupt viewer exit, local lock, elevation prompts and normal application exit individually. Confirm no keys or buttons remain down on return, the second device starts in View Only and removal persists across restart. Do not send real passwords or use a production desktop for this test. Automated protocol and adapter checks cannot certify particular drivers, display timings, tray placement or physical input behavior.
