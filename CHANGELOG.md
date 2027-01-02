# Changelog

## [0.10.0](https://github.com/onyedikachi-david/oars/compare/v0.9.1...v0.10.0) (2027-01-02)


### Added

* **native:** install updates automatically and show the real version ([#34](https://github.com/onyedikachi-david/oars/issues/34)) ([8f90d24](https://github.com/onyedikachi-david/oars/commit/8f90d2448bd8917ccbeeaff8067305e16560634b))


### Fixed

* **ci:** detach the macOS disk image by device when packaging ([#35](https://github.com/onyedikachi-david/oars/issues/35)) ([d053e7f](https://github.com/onyedikachi-david/oars/commit/d053e7fad718b3528024f6a80dc6d581d739a9c5))


### Continuous integration

* keep releases as drafts until their packages are attached ([#32](https://github.com/onyedikachi-david/oars/issues/32)) ([08456d9](https://github.com/onyedikachi-david/oars/commit/08456d918b16ed9e8d19518b6e50a537f9ff0728))

## [0.9.1](https://github.com/onyedikachi-david/oars/compare/v0.9.0...v0.9.1) (2027-01-01)


### Fixed

* **ci:** wait for the first frame in the Linux smoke check ([#31](https://github.com/onyedikachi-david/oars/issues/31)) ([c2318b7](https://github.com/onyedikachi-david/oars/commit/c2318b765785a5d2b79c8dc8afe66617f6547907))
* **native:** avoid use-after-free when starting a broadcast ([#28](https://github.com/onyedikachi-david/oars/issues/28)) ([08df943](https://github.com/onyedikachi-david/oars/commit/08df943fd6d31c0d3231b1a1dc79792c70a547de))
* **native:** resolve rclone config under $HOME for backup commands ([#27](https://github.com/onyedikachi-david/oars/issues/27)) ([a33f445](https://github.com/onyedikachi-david/oars/commit/a33f44521f9f746980de82538e21137f22f10716))
* **native:** support Ed25519 host keys and multi-line text in lists ([#30](https://github.com/onyedikachi-david/oars/issues/30)) ([2f309da](https://github.com/onyedikachi-david/oars/commit/2f309da4e81096a8dc58cf0062fa33eec137f5f8))

## [0.9.0](https://github.com/onyedikachi-david/oars/compare/v0.8.0...v0.9.0) (2026-12-31)


### Added

* **native:** full desktop feature parity, Exa Phase 1/2, Liquid Glass UI, and CPU/RAM optimization ([#25](https://github.com/onyedikachi-david/oars/issues/25)) ([4db2493](https://github.com/onyedikachi-david/oars/commit/4db24939d788c183303073c21c3b383a524940ea))
* **website:** add TryMacApps badge for directory listing ([#20](https://github.com/onyedikachi-david/oars/issues/20)) ([7795b6e](https://github.com/onyedikachi-david/oars/commit/7795b6e250cb44486f75218f9f8d2d44ec483826))
* **website:** add Vercel Web Analytics ([#23](https://github.com/onyedikachi-david/oars/issues/23)) ([810f2e9](https://github.com/onyedikachi-david/oars/commit/810f2e92cab9d6430c88efee7cc07c66851774e6))
* **website:** redesign landing page with Swell layout and brass accent ([#24](https://github.com/onyedikachi-david/oars/issues/24)) ([94a3fcc](https://github.com/onyedikachi-david/oars/commit/94a3fcc2c40304a24fe52a793c506c68ba51eac1))
* **website:** track and display release download counts ([#22](https://github.com/onyedikachi-david/oars/issues/22)) ([147d693](https://github.com/onyedikachi-david/oars/commit/147d693088ec3b19088c810e4649c9bedf3fa1e8))


### Fixed

* **ci:** build cached native CLI with baseline CPU instructions ([a2f04b2](https://github.com/onyedikachi-david/oars/commit/a2f04b2912ae425eacd6b0f5e0e9517bd1746346))
* **ci:** serialize macos-26 jobs and deflake LogsTab integration tests ([a21b143](https://github.com/onyedikachi-david/oars/commit/a21b14313a72c732a8f0ea3847ad90d33acfd042))

## [0.8.0](https://github.com/onyedikachi-david/oars/compare/v0.7.0...v0.8.0) (2026-09-24)


### Added

* **website:** add roadmap, SEO, and branded social previews ([#18](https://github.com/onyedikachi-david/oars/issues/18)) ([602c9d8](https://github.com/onyedikachi-david/oars/commit/602c9d8c3a618f639e59057163e894e33b8af35e))

## [0.7.0](https://github.com/onyedikachi-david/oars/compare/v0.6.0...v0.7.0) (2026-09-23)


### Added

* add in-app update dialog and idle installation ([#17](https://github.com/onyedikachi-david/oars/issues/17)) ([328cf87](https://github.com/onyedikachi-david/oars/commit/328cf8766ee3283c5767a4e2e798032ecde471f2))
* add signed macOS updates and Linux release notifications ([#15](https://github.com/onyedikachi-david/oars/issues/15)) ([93e4db4](https://github.com/onyedikachi-david/oars/commit/93e4db4f43557f67aa3fb210080939eb1f17680f))

## [0.6.0](https://github.com/onyedikachi-david/oars/compare/v0.5.0...v0.6.0) (2026-09-12)


### Added

* add Intel macOS releases and Homebrew platform support ([#13](https://github.com/onyedikachi-david/oars/issues/13)) ([a6404e0](https://github.com/onyedikachi-david/oars/commit/a6404e054cff66835ca36abba0ea4d16fee940f8))

## [0.5.0](https://github.com/onyedikachi-david/oars/compare/v0.4.0...v0.5.0) (2026-09-10)


### Added

* **website:** add measured memory benchmark chart ([41b43e3](https://github.com/onyedikachi-david/oars/commit/41b43e37db4451c62b012c2650ed3a4fd49ca161))
* **website:** add measured memory benchmark chart ([60fc5bc](https://github.com/onyedikachi-david/oars/commit/60fc5bcb5703bc25555e59f09053ae32dfdce3f7))

## [0.4.0](https://github.com/onyedikachi-david/oars/compare/v0.3.0...v0.4.0) (2026-09-09)


### Added

* add scrollable server workspace and Smol LaunchPad badge ([a759efc](https://github.com/onyedikachi-david/oars/commit/a759efcc460d679f9890821673830862b67f965f))
* add scrollable server workspace and Smol LaunchPad badge ([17e7abc](https://github.com/onyedikachi-david/oars/commit/17e7abcdf276fad9b350f9fd19fe26ebb80098a6))

## [0.3.0](https://github.com/onyedikachi-david/oars/compare/v0.2.0...v0.3.0) (2026-09-08)


### Added

* add Product Hunt badge to README and website ([3321fda](https://github.com/onyedikachi-david/oars/commit/3321fdae1ee3d333a603aded04401d5bcf75638c))
* add Product Hunt badge to README and website ([72072be](https://github.com/onyedikachi-david/oars/commit/72072be486202d9cb6030f0581e03841c5b2fbff))

## [0.2.0](https://github.com/onyedikachi-david/oars/compare/v0.1.0...v0.2.0) (2026-09-07)


### Added

* **ai:** add secure conversational operations ([b2b45ec](https://github.com/onyedikachi-david/oars/commit/b2b45ecd13a29e6dc0521ba771e0a581f6039102))
* **ai:** add secure conversational operations ([e01c646](https://github.com/onyedikachi-david/oars/commit/e01c646f393cdac5fdec752ece8b1e39bfeaaa03))
* **ai:** add tested provider tool capabilities ([ec1e832](https://github.com/onyedikachi-david/oars/commit/ec1e83246f7cad825a67bc0fdfc785c2c65dbb76))
* **ai:** complete conversational tool UX ([52419e2](https://github.com/onyedikachi-david/oars/commit/52419e241a891b9d0bad7ada00edce620aa8d2fd))
* **ai:** continue tool calls with reviewed output ([48a8dbd](https://github.com/onyedikachi-david/oars/commit/48a8dbd68ea7741aacc6e7126f8fd9e312d4ef8a))
* **ai:** journal reviewed provider tool calls ([11a7749](https://github.com/onyedikachi-david/oars/commit/11a7749de5c3656ef7d8c18f142e60a7f894e3d1))
* **ai:** parse Chat Completions tool calls ([664c128](https://github.com/onyedikachi-david/oars/commit/664c12895b7f54dd4ed217ea30e23de161155586))
* **ai:** parse Responses function calls ([56caaf9](https://github.com/onyedikachi-david/oars/commit/56caaf959dca905914f0f485cccc5c725d7c77c4))
* **ai:** validate provider-neutral tool calls ([aef2402](https://github.com/onyedikachi-david/oars/commit/aef2402ad03cbaf85320783ae0e0884a820fa3a5))
* **backups:** complete spec 10 and define AI terminal ([78157f2](https://github.com/onyedikachi-david/oars/commit/78157f2489ec592bd8281f9a67513acdf11cf7ae))
* redesign website and add latest-release downloads ([2524671](https://github.com/onyedikachi-david/oars/commit/2524671126204e8406f02b1bb272153c289a1e56))
* redesign website and add latest-release downloads ([3823ea6](https://github.com/onyedikachi-david/oars/commit/3823ea608995647935023012febba682ea4393f4))
* refine Oars workflows and add public screenshot showcase ([bc238e9](https://github.com/onyedikachi-david/oars/commit/bc238e9e7b25c72e4d6c98d84a9573366cfca273))
* refine Oars workflows and add public screenshot showcase ([ecabc3e](https://github.com/onyedikachi-david/oars/commit/ecabc3e07bfa9779e14b91ebde27fb5801f62509))


### Fixed

* **ai:** journal exact tool-result continuation with replay guard ([e7d86a5](https://github.com/onyedikachi-david/oars/commit/e7d86a53f4d1269423c5ae1c1b3a5ec48d572723))
* **backups:** use sync-capable parent handle ([fb884cc](https://github.com/onyedikachi-david/oars/commit/fb884cc485a977b12fcc282885fda86fa0d9c56a))


### Documentation

* **ai:** record Spec 19 release evidence ([eb71068](https://github.com/onyedikachi-david/oars/commit/eb71068eb0605ce9d5c7264020282b7b158fa4e3))
* capture Spec 10 implementation guide (NEXT-SPEC) ([fc2d187](https://github.com/onyedikachi-david/oars/commit/fc2d187681e8d70cf85c4ab4001b068c622aae6a))
* define native AI tools follow-up ([cae09db](https://github.com/onyedikachi-david/oars/commit/cae09db8a1c616499a2f9d9063adc04cd38d09f5))
* mark spec 10 as in-progress on feat/spec-10-backups ([3d59555](https://github.com/onyedikachi-david/oars/commit/3d595555e99554948eee09bdd45e360cacbf11a7))


### Continuous integration

* automate changelog and desktop releases ([778f510](https://github.com/onyedikachi-david/oars/commit/778f5105b9fe9948e0d432ecb18ad8cf3c4f54c8))
