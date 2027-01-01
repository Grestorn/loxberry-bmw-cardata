#### 1.2.1 (2027-01-01)

##### Chores

*  ignore .playwright-mcp (55dc3810)

##### Documentation Changes

*  fill in missing changelog entries (3da36e56)
*  update bin and cron READMEs for multi-account layout (98c32001)

##### New Features

*  split bundled BMW descriptor messages (4ff76054)

##### Bug Fixes

*  exclude log and data folders from plugin zip (4583c0ff)
*  bridge log handling (1d6e0378)
*  prevent command injection and path traversal via account parameter (2a27efc1)
* **bridge:**  Wait before the next connection cycle after an error (4ab1cf92)

##### Other Changes (improve)

*  connection cycle diagnostics and reconnect backoff (28e0acae)

#### Unreleased

##### New Features

* **Bridge:**  Bundled BMW messages with several descriptors are forwarded as one message per descriptor, so the MQTT Gateway creates the same subtopics as for unbundled messages (4ff76054)

##### Bug Fixes

* **Bridge:**
  *  No more busy loop after an error: with an expired token the bridge waits for new tokens instead of reconnecting nonstop (which used a whole CPU core and filled the disk with log messages), and a failed connection setup uses the reconnect delay ([#3](https://github.com/Grestorn/loxberry-bmw-cardata/pull/3), contributed by stefan01220) (4ab1cf92)
  *  Log handling: log lines are written immediately, a new log session is started when LoxBerry's log maintenance removed the file, daemon errors go to a per-account file, and `bridge-control.sh logs`/`status` show the current bridge log (1d6e0378)
* **Security:**  Prevent command injection and path traversal via the account parameter of the web interface (2a27efc1)
* **Plugin ZIP:**  Local `log` and `data` folders are no longer packaged; a packaged `data/config.json` would have triggered the v1 to v2 migration (4583c0ff)

##### Other Changes (improve)

* **Bridge:**  Each connection logs how long it lasted and how many messages it delivered, a warning names the likely causes when BMW drops a connection without data, and the reconnect delay is only reset after a connection stayed up for 60 seconds (28e0acae)

##### Documentation

*  Updated bin and cron READMEs for the multi-account layout (98c32001)

#### 1.2.0 (2026-03-14)

##### New Features

*  Multi-account support: several BMW accounts, each with its own configuration, tokens and bridge process. Installations of 1.x are migrated to an account named `default` on upgrade (d1dec1ec)

#### 1.1.0 (2025-12-07)

##### New Features

* **UI:**  Show the device code, for cases where the BMW login asks for it even though it is part of the URL (3fc82209, f31ad4d6)

#### 1.0.0 (2025-11-06)

##### Continuous Integration

*  Improved local dev environment (7d472f5d)

##### Bug Fixes

* **UI:**  Added missing style definitions (2855cbf2)
*  Tightened logging and timing (35b903a7)

##### Other Changes (improve)

* **Help:**
  *  Blur VIN and Client-ID (a68ad3ed)
  *  Fixed help texts to fit small frame (ba6b510d)

#### 0.4.8 (2025-10-10)

##### Continuous Integration

*  Added test deployment scripts (23b8158a)

##### Bug Fixes

* **UI:**  Fixed "BMW Anmeldung" button (ed8a8dcf)
*  Fixed "BMW Anmeldung" button (d0ee02ed)

#### 0.4.7 (2025-10-10)

##### Bug Fixes

*  Fixed "BMW Anmeldung" button (50b0254d)

#### 0.4.6 (2025-10-10)

##### New Features

*  Added online help (29783398)

##### Bug Fixes

* **UI:**  Fixed missing icons (69186abd)
*  Improved changelog handling (fd203f31)

#### 0.4.5 (2025-10-10)

##### Bug Fixes

* Fix bug breaking the UI (17df01b)

#### 0.4.4 (2025-10-10)

##### Bug Fixes

* Bugfix in Message-Loop: Messages stopped transmitting after the first reconnect (78b0214)
* Lower log level in the token manager while the API is not yet registered (c3d03243)

##### Other Changes

* UI Improvements: Step indicators, active tab marking (78b0214)
* Local development environment (9fd41ab6)
* Updated README (c3d03243)

#### 0.4.3 (2025-10-08)

##### Other Changes

* Faster reconnect when the token was updated (88eaa43a)

#### 0.4.2 (2025-10-08)

##### Other Changes

* Faster reconnect when the token was updated (6a7f8182)
* Fixed documentation (5e9f7f40)

#### 0.4.1 (2025-10-08)

##### Bug Fixes

* Fixed authentication reset (24bcb0bc)

#### 0.4.0 (2025-10-08)

Initial Release

##### Bug Fixes

* Fixed authentication reset (e71f6e00)

##### Documentation

* Added documentation (1463e985)
