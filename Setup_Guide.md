# Rift setup and diagnostics

## Set up Rift

1. Open Rift. On iPhone or iPad, choose **Get Started**. On Apple TV, choose **Set Up on Apple TV** or copy an existing setup from your iPhone or iPad.
2. On **Connect Your Servers**, connect one or more services using the instructions below. Choose **Set Up Later** if you want to finish without connecting a server. You can connect it from **Settings → Servers** later.
3. Wait for Rift to find your libraries. On **Choose Your Libraries**, leave the movie and TV libraries you want to browse or search selected. If the scan fails, choose **Retry Library Scan** on the server screen and open **Diagnostics** if it keeps failing.
4. Choose a default server if the same title is available on several servers. Leave it on **Automatic** if you have no preference. You can still choose another source from a title’s page.
5. Review your joined libraries. Rift groups selected libraries with the same name and media type. To join libraries with different names, go to **Settings → Joined Libraries → Join Libraries Manually** after setup.
6. Choose **Open Rift**. Check that your libraries appear, then play a title to confirm your setup.

### Connect Plex

Choose **Link Plex**. On a phone or computer, open the Plex link page, sign in to the Plex account that has access to your libraries, and enter the code displayed in Rift. On Apple TV, you can scan the QR code to open the link page. If the code expires, choose **Generate a New Code**. [Plex link page](https://plex.tv/link)

### Connect Jellyfin or Emby

Choose **Connect Jellyfin** or **Connect Emby**. If the demo address is filled in, choose **Use My Server**. Enter the full address you use to open your server, including its port or custom path if it has one. For example, `https://media.example.com/jellyfin` includes a custom path. Sign in with your Jellyfin or Emby account for that server. Use HTTPS when available. If you want to try the built-in demo, use the demo sign-in shown in Rift.

### Copy setup to Apple TV

Use the same local network and Apple Account or Family Sharing on both devices. On iPhone or iPad, choose **Send Setup to Apple TV** at the end of setup or open **Settings → Device Sync**, then choose **Allow Transfer**. On a supported Apple TV 4K, choose **Set Up with iPhone or iPad** on the welcome screen or open **Settings → Device Sync**. Choose your iPhone or iPad on the TV, then choose **Send Setup** on the phone or tablet. Keep Rift open on both devices until the transfer finishes.

## Find the right log

Open **Settings → Diagnostics**. During setup, **Diagnostics** is also available on the server, library, and nearby pairing screens and after a failed sign-in. Start with the activity and time nearest the problem. A Rift code identifies the type of issue, so different occurrences of the same issue can share a code.

| Where to look | What you’ll find |
| --- | --- |
| **Rift App Errors** | Problems on the device, such as saving sign-ins, copying setup, reading settings, or opening the player. Open an error for steps to try or to prepare a support email. |
| **Media Server Errors** | Problems signing in to a server, finding libraries, connecting, or reading a stream. The log stays on the device and can include server addresses and media titles. |
| **Playback Log** | A timeline of what the player tried, including retries and fallback attempts. Check the app or server log around the same time to find the cause of a playback failure. |

When contacting Rift Support, include the **RIFT number**, the activity, and what you did just before the error. If a system detail or HTTP status appears, include it too. Use the selected app error to prepare an email on iPhone or iPad, or to display an email QR code on Apple TV. Leave passwords, active link codes, and other credentials out of the message.

## Rift app codes

| Code | What happened | What to try |
| --- | --- | --- |
| RIFT-1001 | Rift couldn’t finish an action on this device. | Reopen Rift and retry the activity shown. Report the error if it returns. |
| RIFT-1002 | Rift couldn’t prepare settings, a transfer, or a request. | Retry the activity shown. Report the code if it keeps failing. |
| RIFT-1003 | Rift couldn’t read saved or transferred information. | For Device Sync, update Rift on both devices and send again. For a saved setting, reopen Rift and review that setting. |
| RIFT-1004 | A saved sign-in was unreadable. | Reconnect the affected account in **Settings → Servers**. |
| RIFT-1005 | Rift couldn’t read a sign-in from secure storage. | Unlock the device, reopen Rift, and reconnect the account if needed. |
| RIFT-1006 | Rift couldn’t save a sign-in to secure storage. | Unlock the device and retry signing in. Report the code if it still fails. |
| RIFT-1007 | Rift couldn’t remove a saved sign-in. | Unlock the device, reopen Rift, and retry the removal. |
| RIFT-1008 | Rift couldn’t validate the setup being copied. | Check that the source device can open its libraries, then send setup again. |
| RIFT-1009 | The setup was too large to copy. | Connect the servers and choose libraries manually on the destination device. |
| RIFT-1010 | The player had no stream ready. | Reopen the title or choose another server. |
| RIFT-1011 | The device’s playback services restarted. | Start playback again. Restart the device if the error keeps returning. |
| RIFT-1012 | The device ran out of a playback resource or the decoder was briefly unavailable. | Check free storage, close other playback apps, and retry. |
| RIFT-1013 | The player was denied access to a local file. | Reopen the title. If a download fails, try streaming it. |
| RIFT-1014 | Rift couldn’t create the support email QR code. | Email Rift Support from another device and include the original error code. |
| RIFT-1015 | The operating system flagged a general Rift problem. | Report the activity and what you noticed if it happens again. |
| RIFT-1016 | Nearby pairing couldn’t start. | Put both devices on the same network, reopen Device Sync, and choose **Allow Transfer** again. |
| RIFT-1017 | Device Sync timed out. | Keep Device Sync open on both devices and start the transfer again. |
| RIFT-1018 | The connection closed during Device Sync. | Keep both devices on the same network and try again. |
| RIFT-1019 | Apple TV received the setup but couldn’t save it. | Check Diagnostics on Apple TV for the underlying error, then retry. |
| RIFT-1020 | One device uses a setup format the other device doesn’t support. | Update Rift on both devices, then send setup again. |
| RIFT-1031 | Rift closed unexpectedly. | Reopen Rift. If it happens again, report what you did before it closed. |
| RIFT-1032 | Rift stopped responding. | Reopen Rift and report which screen stopped responding if it happens again. |
| RIFT-1033 | The system flagged high processor use. | Reopen Rift and report what was running if the issue returns. |
| RIFT-1034 | The system flagged heavy storage activity. | Reopen Rift and report what was running if the issue returns. |
| RIFT-1035 | The system flagged high memory use. | Reopen Rift and report what was open if the issue returns. |
| RIFT-1036 | Rift took too long to open. | If it keeps happening, report how long the app takes to open. |

## Media server codes

| Code | What happened | What to try |
| --- | --- | --- |
| RIFT-2001 | The server rejected the sign-in (HTTP 401). | Check your login in the server’s web app and sign in again in Rift. |
| RIFT-2002 | The server denied access (HTTP 403). | Ask the owner to check your account’s permissions. |
| RIFT-2003 | The server couldn’t find the item or request (HTTP 404). | Check the address and try opening the item in the server’s web app. |
| RIFT-2004 | The server or its proxy timed out (HTTP 408 or 504). | Retry once, then check whether the item opens directly in the server’s web app. |
| RIFT-2005 | The server is limiting requests (HTTP 429). | Wait a moment before retrying. |
| RIFT-2006 | The server or proxy reported an internal problem (other HTTP 5xx). | Check the server’s web app. If it fails there too, ask the owner to check the server logs. |
| RIFT-2007 | The server returned another unexpected HTTP status. | Check the address and try the activity in the server’s web app. |
| RIFT-2008 | The device didn’t get a response in time. | Check that the server is running and reachable from this device, then retry. |
| RIFT-2009 | The device couldn’t look up the server name. | Check the address for typos and try it in a browser on the same network. |
| RIFT-2010 | The device couldn’t reach the server or lost its connection. | Check Wi-Fi and the address. For a home server, check the local network and Rift’s Local Network permission if prompted. |
| RIFT-2011 | The device couldn’t make or verify a secure connection. | Check the HTTPS address and ask the server owner to verify the security certificate. |
| RIFT-2012 | Another network problem prevented the request. | Check connectivity and open the server address from the same network. |
| RIFT-2013 | Rift couldn’t use the address entered. | Enter the full address, including `https://` or `http://`, port, and any custom path. |
| RIFT-2014 | The service sent a kind of reply Rift wasn’t expecting. | Confirm the address points to the intended server and check whether a proxy or sign-in page is in front of it. |
| RIFT-2015 | Rift couldn’t read the reply. | Check the full address, including any custom path, and make sure it opens the right service. |
| RIFT-2016 | The request failed for another reason. | Retry the activity and see if it also fails in the server’s web app. |
| RIFT-2017 | Plex didn’t offer a usable HTTPS connection. | Check that the Plex server is online and reachable over a secure connection. |
| RIFT-2018 | No media servers were available to the Plex account. | Verify the account, check that the server is online, and accept any pending library share. |
| RIFT-2019 | The account had no available movie or TV libraries. | Check library access in the server’s web app, then retry the scan. |
| RIFT-2020 | The server didn’t return details for a title. | Check whether the title still opens in the server’s web app, then refresh the library. |
| RIFT-2021 | The server didn’t provide a stream Rift could play. | Try a different copy or quality, or ask the owner to check server conversion settings. |
| RIFT-2022 | The stream didn’t send enough video in time. | Retry on a stable connection, use a lower quality, or choose another server. |
| RIFT-2023 | Rift couldn’t continue reading the video stream. | Try the title in the server’s web app or choose another copy. |
| RIFT-2024 | The Plex link code expired before approval. | Choose **Generate a New Code**, then approve the new code on the Plex link page. |

## Playback log codes

| Code | What happened | What to try |
| --- | --- | --- |
| RIFT-3001 | The player couldn’t start or continue playback. | Check the app and server logs at the same time. If the player didn’t recover, retry or choose another source. |
| RIFT-3002 | The server didn’t receive a playback update. | Check the server connection, then refresh the library if the resume position looks wrong. |
| RIFT-3003 | Rift couldn’t apply a playback setting to the stream. | Try the automatic option, a different track, or another copy. |
