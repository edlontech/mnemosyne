# Changelog

## [0.12.0-rc.1](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.12.0-rc.0...mnemosyne-v0.12.0-rc.1) (2026-12-15)


### ⚠ BREAKING CHANGES

* **maintenance:** return synchronous decay batches with resumable cursors
* **maintenance:** remove tag, intent and semantic consolidation

### Features

* **maintenance:** return synchronous decay batches with resumable cursors ([09c4b24](https://github.com/edlontech/mnemosyne/commit/09c4b24083a417dd297e4a0b86afec11982f5481))


### Code Refactoring

* **maintenance:** remove tag, intent and semantic consolidation ([90675ed](https://github.com/edlontech/mnemosyne/commit/90675ed4dd21d08642814c749004555591b4f6c4))

## [0.12.0-rc.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.11.0...mnemosyne-v0.12.0-rc.0) (2026-12-15)


### ⚠ BREAKING CHANGES

* **intent-merger:** remove the unused write-time merge/2 and its telemetry event
* **maintenance:** bound legacy triggers and report busy admission
* **ingestion:** defer intent similarity until maintenance

### Features

* **in-memory:** persist pending generations alongside DETS records ([2faa93b](https://github.com/edlontech/mnemosyne/commit/2faa93b12a7e47fedf80150a4288f9a083fefbd6))
* **in-memory:** support scoped incremental graph maintenance ([bf36ded](https://github.com/edlontech/mnemosyne/commit/bf36ded027d34cc75e7fdbbee7474d9798f84c57))
* **ingestion:** defer intent similarity until maintenance ([7f475a1](https://github.com/edlontech/mnemosyne/commit/7f475a192ccdb59bcc22e27cec2a33961b9184ca))
* **maintenance:** bound legacy triggers and report busy admission ([86c954b](https://github.com/edlontech/mnemosyne/commit/86c954b055e6153ceb5da3dd2e91b72538100894))
* **maintenance:** define incremental backend and batch contracts ([6bab926](https://github.com/edlontech/mnemosyne/commit/6bab926bace7efdf49d1283d60fc79e616f05901))
* **maintenance:** expose authorized batch and backlog APIs ([b1ae0f0](https://github.com/edlontech/mnemosyne/commit/b1ae0f0e0183684144e11454674b269d622e5ab2))
* **maintenance:** run one retryable batch synchronously ([6bc9a42](https://github.com/edlontech/mnemosyne/commit/6bc9a426ac9c7e7f25edf5bf6f7c41779b9079e0))


### Bug Fixes

* **maintenance:** report busy while a legacy pass waits behind a write ([61626e7](https://github.com/edlontech/mnemosyne/commit/61626e71c5db1e94c24d99f8470a9446985ad2f6))


### Code Refactoring

* **intent-merger:** remove the unused write-time merge/2 and its telemetry event ([f80f69c](https://github.com/edlontech/mnemosyne/commit/f80f69c6113943c9c654b9bdd9558e717ac33094))

## [0.11.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.10.0...mnemosyne-v0.11.0) (2026-12-11)


### Features

* **graph-backend:** Added optional get_tags_by_match_keys/2 and get_nearest_nodes/5 so tag dedup and recall routing stop loading every node ([b1532eb](https://github.com/edlontech/mnemosyne/commit/b1532eb0790db3eb1b8ee1c695cfe04508e636b2))
* **tag-consolidation:** Merged plural tag variants with Inflex without a model call ([08914e4](https://github.com/edlontech/mnemosyne/commit/08914e4151bb5c790b74840587996c21fd9f3ab6))
* **tag-deduplication:** Normalized tag labels before saving and matched stored tags by exact label ([073c955](https://github.com/edlontech/mnemosyne/commit/073c9558641ca99b4caa12f3a59c2a345e7b830e))


### Performance Improvements

* **forget:** Fetched receipt nodes in one call and pruned orphans only among their neighbours ([5eb1019](https://github.com/edlontech/mnemosyne/commit/5eb1019eaa1034c83038b6e8e4523b62d332ffcc))
* **memory-store:** Ran ingestion commits and forgets inside the write task ([8e41a15](https://github.com/edlontech/mnemosyne/commit/8e41a1567d6dd3797dcbaf5f38506eeca3c34025))

## [0.10.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.9.0...mnemosyne-v0.10.0) (2026-12-09)


### Features

* Added a salience overlay and rerank threshold, and skipped the episodic fallback when every fact is rejected ([0db3fa5](https://github.com/edlontech/mnemosyne/commit/0db3fa5048f124d42301059035c620b7a61d7193))
* **prompts:** Added the MergeTag prompt ([4218a6f](https://github.com/edlontech/mnemosyne/commit/4218a6fe776c6177d387663c148faf218b74b9d4))
* **tag-consolidation:** Added TagConsolidator to merge tags naming the same entity ([bff206b](https://github.com/edlontech/mnemosyne/commit/bff206bc52280e3832ea7ac6275d94b00a89b3c5))
* **tag-consolidation:** Exposed consolidate_tags/2 on the maintenance lane ([87fbe82](https://github.com/edlontech/mnemosyne/commit/87fbe82a1ca23237ab65bb749feed0fa54a61269))
* **tag-deduplication:** Match plural and separator variants and ask for canonical concept names ([335bfb3](https://github.com/edlontech/mnemosyne/commit/335bfb35edff1a6b1c6f6d5638f8451b98a659ce))
* **tag-deduplication:** Resolved new tags against stored aliases ([a9f3227](https://github.com/edlontech/mnemosyne/commit/a9f3227b3fe4f7bf49c1d60872c2577698e2c2fe))
* **tag:** Added aliases to Tag nodes, custom backends must default the field for stored tags ([5c13781](https://github.com/edlontech/mnemosyne/commit/5c1378188f06e2833ec822a80cb43c0550bd9024))


### Bug Fixes

* **tag-consolidation:** Tolerated stored tags without the aliases field ([101ed54](https://github.com/edlontech/mnemosyne/commit/101ed54e1b9afd1db0af48f7f3a30da367141f6e))

## [0.9.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.8.0...mnemosyne-v0.9.0) (2026-11-18)


### ⚠ BREAKING CHANGES

* Batched step annotation, merged recall planning, optional reasoning and decision model support

### Features

* Added recall reference time and trajectory event time ([3211064](https://github.com/edlontech/mnemosyne/commit/3211064d1e6e43dee567959567a903eb3fe9343f))
* Batched step annotation, merged recall planning, optional reasoning and decision model support ([1809cdb](https://github.com/edlontech/mnemosyne/commit/1809cdb1423147fd0868f15720dfef1887affdfd))
* Extract facts per step and made the segmentation threshold configurable ([eb53897](https://github.com/edlontech/mnemosyne/commit/eb53897c56d82e3f72d94d84b0ddb0a4d64a78cd))


### Bug Fixes

* Aligned reasoning and state prompts with PlugMem ([e53004a](https://github.com/edlontech/mnemosyne/commit/e53004af322aeeb9d1969ffda238d7a35b22659d))
* Replaced per-pair Nx tensors in cosine similarity with plain arithmetic ([65a0d6d](https://github.com/edlontech/mnemosyne/commit/65a0d6d8556238beb8c6f84ee5eb8476b35fdf47))

## [0.8.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.7.0...mnemosyne-v0.8.0) (2026-11-13)


### ⚠ BREAKING CHANGES

* **retrieval:** threshold on raw cosine, rank once with value function, expose reasoned sources

### Features

* **telemetry:** Added recall metrics for timing/hits ([f131abc](https://github.com/edlontech/mnemosyne/commit/f131abcfecb20955e7cb372936abde185184c6bc))


### Bug Fixes

* **retrieval:** threshold on raw cosine, rank once with value function, expose reasoned sources ([962976a](https://github.com/edlontech/mnemosyne/commit/962976af5d1c03fef5f79452d128d7217530accf))
* Updated deps for CVEs ([b352922](https://github.com/edlontech/mnemosyne/commit/b35292246856f893e1731a1c9aeb97ff6c2284c1))

## [0.7.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.6.1...mnemosyne-v0.7.0) (2026-10-13)


### Features

* **config:** Make procedural memory extraction optional ([0cdab17](https://github.com/edlontech/mnemosyne/commit/0cdab173a2074969ad49af1d1237d9bb41506a6d))
* **pipeline-perf:** Batch episode standardization and parallelize trajectory extraction ([fe56258](https://github.com/edlontech/mnemosyne/commit/fe562582fba478bce03b8aa3bdb4b14ce31b2b39))


### Bug Fixes

* Match stored intents by raw cosine instead of value-function score ([d647ab4](https://github.com/edlontech/mnemosyne/commit/d647ab4e07cce4b60ad1a325ec31b72dd9037134))
* report semantic provenance fallbacks and invalid source steps ([5aa65e7](https://github.com/edlontech/mnemosyne/commit/5aa65e7d3ba4292db297b9399a13f2b4f9b764fb))
* Route retrieval through Tag/Intent nodes matched by query and tags ([3bec89f](https://github.com/edlontech/mnemosyne/commit/3bec89f085479449c9552e90345a019715c64d87))

## [0.6.1](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.6.0...mnemosyne-v0.6.1) (2026-10-05)


### Bug Fixes

* **access-control:** Memories without audience are treated as public ([6a0350a](https://github.com/edlontech/mnemosyne/commit/6a0350a1a23bb690f04727c62fbc0368a01c4b5b))
* **memory:** Hibernate the memory store if not active ([a4a3873](https://github.com/edlontech/mnemosyne/commit/a4a38738e1f820d0e7728eb861bbdc9f197d3c6d))

## [0.6.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.5.1...mnemosyne-v0.6.0) (2026-09-25)


### Features

* Implemented 'forget' to allow selective pruning by source nodes ([e8092bb](https://github.com/edlontech/mnemosyne/commit/e8092bb12eb8a5d1fb30dff7f60ba9706b464b7a))

## [0.5.1](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.5.0...mnemosyne-v0.5.1) (2026-09-21)


### Bug Fixes

* allow empty semantic extraction results ([340c343](https://github.com/edlontech/mnemosyne/commit/340c34339edffef82373cb8ef1f1c83cc3b0a2ea))

## [0.5.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.4.0...mnemosyne-v0.5.0) (2026-09-21)


### Features

* preserve custom trajectory metadata on nodes ([b1c13e3](https://github.com/edlontech/mnemosyne/commit/b1c13e3027b480e65565395e6be8092d2a0b34d2))


### Bug Fixes

* **tag-deduplication:** Batch duplicates resolve links regardless of id order ([a19594e](https://github.com/edlontech/mnemosyne/commit/a19594e4faaf0452e7139e664c61975eff349856))

## [0.4.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.3.2...mnemosyne-v0.4.0) (2026-09-11)


### Features

* **access-control:** Added support for Access controlled memories ([8e8d675](https://github.com/edlontech/mnemosyne/commit/8e8d675a5071e0c53374fe120481b86a1378e7b9))
* **memory:** Allows ingestion without procedural instructions ([793a420](https://github.com/edlontech/mnemosyne/commit/793a42083567635d3b9e20645c33f41c60a48879))

## [0.3.2](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.3.1...mnemosyne-v0.3.2) (2026-09-11)


### Features

* Added support to ReqLLM provider ([7cd95c6](https://github.com/edlontech/mnemosyne/commit/7cd95c661859dbc9f6cad2723f155e4deda300ae))

## [0.3.1](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.3.0...mnemosyne-v0.3.1) (2026-09-03)


### Features

* **adapters:** preserve model usage costs ([6290ed9](https://github.com/edlontech/mnemosyne/commit/6290ed9e2015ad5d7411fa9f28f34f2a57dd9fda))
* **ingestion:** attribute model call costs ([c1c26d6](https://github.com/edlontech/mnemosyne/commit/c1c26d60fd8ee8515274fcdf8789fceac27a3e1d))
* **maintenance:** attribute model call costs ([4d3769a](https://github.com/edlontech/mnemosyne/commit/4d3769adcb4b72e469af268dc799a86c3fad65c2))
* **recall:** attribute model call costs ([680916a](https://github.com/edlontech/mnemosyne/commit/680916ace11437dfd26a01016193208653674a2b))
* **repos:** add telemetry labels and model context ([a894509](https://github.com/edlontech/mnemosyne/commit/a8945092f2439fb6ad475123da0082c1815e37a4))
* **telemetry:** add model call gateway ([960eb6a](https://github.com/edlontech/mnemosyne/commit/960eb6a83b6443f3b9000a0eb74666b9c07c498e))
* **telemetry:** log model call costs ([e390f91](https://github.com/edlontech/mnemosyne/commit/e390f917bd11a8f622db71fcfd46d11aaf0f2123))


### Bug Fixes

* assign node timestamps at runtime ([e77185b](https://github.com/edlontech/mnemosyne/commit/e77185b14b2c71e1e523564f1dc653678a1b1dfb))
* Reduced default budget and recall hops, batching embeding ([af70040](https://github.com/edlontech/mnemosyne/commit/af7004005be908a54a2948afe9e44ea4913f7435))
* soften memory recency decay ([dbd3e8d](https://github.com/edlontech/mnemosyne/commit/dbd3e8d2d4d25c8247325ecbc086c692e37d8688))

## [0.3.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.2.0...mnemosyne-v0.3.0) (2026-08-26)


### Features

* **api:** expose trajectory ingestion ([f2206bc](https://github.com/edlontech/mnemosyne/commit/f2206bc8da9b2db352255483970592d27117cd03))
* **backend:** persist ingestion receipts ([aea7735](https://github.com/edlontech/mnemosyne/commit/aea7735b2a9bcde6ba270871a7a9a41c54c2041f))
* **ingestion:** build trajectory pipeline ([2d02387](https://github.com/edlontech/mnemosyne/commit/2d023876a81c127d9986f9f4be5899a809c43778))
* **ingestion:** define trajectory contracts ([867e795](https://github.com/edlontech/mnemosyne/commit/867e795cd448c0f61a06486df8f757c0784cd231))
* **notifier:** emit ingestion outcomes ([085c97d](https://github.com/edlontech/mnemosyne/commit/085c97dc473f3c973909a7abf97f51ac3a368c6f))
* **recall:** accept explicit task context ([9b52002](https://github.com/edlontech/mnemosyne/commit/9b520022f1491d14c5fb405bcdfe2f2b9a219af9))
* **store:** coordinate trajectory ingestion ([6765535](https://github.com/edlontech/mnemosyne/commit/6765535937fef2b47e76e2d44b234e7d37365069))


### Bug Fixes

* Fixed default threshold ([d9c8a8d](https://github.com/edlontech/mnemosyne/commit/d9c8a8d1b99fffc52cceca4c7c89c07cacc208aa))

## [0.2.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.6...mnemosyne-v0.2.0) (2026-07-14)


### ⚠ BREAKING CHANGES

* Improved consolidation, hop-control and refinement

### Features

* Improved consolidation, hop-control and refinement ([de620d6](https://github.com/edlontech/mnemosyne/commit/de620d63afc557f47f117e7dd32f1aefe5bfba21))


### Bug Fixes

* Updated to Elixir 1.20 and fixed warnings ([aa8f095](https://github.com/edlontech/mnemosyne/commit/aa8f095321a7dba24eb670b21619601a16def728))

## [0.1.6](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.5...mnemosyne-v0.1.6) (2026-05-08)


### Bug Fixes

* Fixing Tidewave leaking on non-dev envs ([72c8dd7](https://github.com/edlontech/mnemosyne/commit/72c8dd795c44b9529da01b6e6ea5165e7abd0772))
* Updating dependencies ([bd6faf6](https://github.com/edlontech/mnemosyne/commit/bd6faf625dbdc84e098cf52219e35e2bfd9d36ad))

## [0.1.5](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.4...mnemosyne-v0.1.5) (2026-05-01)


### Features

* add GraphRepair maintenance op to scrub dangling link refs ([3317a78](https://github.com/edlontech/mnemosyne/commit/3317a78c32db1d5ef46a4f38a2c27c171b0e09f4))


### Bug Fixes

* add :repair_completed to Notifier event type ([3d389b6](https://github.com/edlontech/mnemosyne/commit/3d389b6d56be8cd5f1222650e02e43e4790ee4a1))
* only stamp reward signal when trajectory had real reward observations ([643594a](https://github.com/edlontech/mnemosyne/commit/643594a95328cdbfc0da0fd01b8b64a945d507ab))
* rewrite semantic consolidator to preserve graph connections on merge ([2655be9](https://github.com/edlontech/mnemosyne/commit/2655be927cfc60f2f5ee6c23d2ec4542192c3f8f))
* skip condemned node_a in consolidator pair discovery ([f4c7cb7](https://github.com/edlontech/mnemosyne/commit/f4c7cb7ed107b81dd95bb5e487ecfc01b6196c10))
* strip back-references when deleting nodes from DETS ([2d2b0e8](https://github.com/edlontech/mnemosyne/commit/2d2b0e8495e926e60834e650d3b7b7a4ff1c735e))

## [0.1.4](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.3...mnemosyne-v0.1.4) (2026-04-10)


### Features

* inject repo_id into backend opts and support default backend ([a45762e](https://github.com/edlontech/mnemosyne/commit/a45762ee3999d701f2c359b19ad261934ba4c783))

## [0.1.3](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.2...mnemosyne-v0.1.3) (2026-04-10)


### Features

* add extraction profiles for domain-specific memory tuning ([537f644](https://github.com/edlontech/mnemosyne/commit/537f644aee39c025efc7fc463606a59438372299))
* add per-hop query refinement to retrieval pipeline ([fbbf01b](https://github.com/edlontech/mnemosyne/commit/fbbf01bc4d2e719d9c6b80c9831aefa22a5c78c4))
* add plain_text field to Source node for debugging ([9f29fa7](https://github.com/edlontech/mnemosyne/commit/9f29fa72876fad1b41072ac164e7ef7b90e7dc71))
* add recall observability with TaggedCandidate and TouchedNode structs ([2c7116d](https://github.com/edlontech/mnemosyne/commit/2c7116d56f02aed940257876179036351b376cec))
* close memory graph structure gaps (typed edges, source embeddings, reward stamping, episodic validation) ([f967e07](https://github.com/edlontech/mnemosyne/commit/f967e07ab58f94a1bffee39f8b2fa9c26a632399))
* close remaining plugmem implementation gaps ([b742ffa](https://github.com/edlontech/mnemosyne/commit/b742ffa1471ea67048db3d41cd9a4d9dc3ec14b7))
* condition subgoal inference on derived state s_t ([8116d1a](https://github.com/edlontech/mnemosyne/commit/8116d1a5354366d5e33d27fee054f48b68396e46))


### Bug Fixes

* add idle :info catch-all and async op state validation in Session ([4d4b85b](https://github.com/edlontech/mnemosyne/commit/4d4b85b1fbc6e50ffd1b32bcea91552feacbd433))
* Added missing append states ([b7c52bb](https://github.com/edlontech/mnemosyne/commit/b7c52bb9e643a91871bfb0ac0e611b7b36cb582a))
* emit notifier events on write lane failures ([6ba2200](https://github.com/edlontech/mnemosyne/commit/6ba2200c5efa007f26f313eb83807f86beeaf1cb))
* guard close drain op against nil episode ([1edeff9](https://github.com/edlontech/mnemosyne/commit/1edeff908957c582b9771130cd88457fd492bf13))
* log append failures at warning level and emit notifier events ([54542cd](https://github.com/edlontech/mnemosyne/commit/54542cded945e138d481f551e4879d2ba578b2cb))
* remove embedding-based tag dedup that collapsed all tags into one ([6c9be89](https://github.com/edlontech/mnemosyne/commit/6c9be8989817ca5ef9779f537a187b0e68815b4a))
* reschedule flush timer after trajectory extraction failure ([c884d9e](https://github.com/edlontech/mnemosyne/commit/c884d9e4254b45fd426cb953b5385fbaab5c6db1))
* resolve dialyzer warnings ([7517951](https://github.com/edlontech/mnemosyne/commit/751795103c73e45655f02eac3626f29f7c6e0127))
* use atom keys in GetSubgoal.parse_response to match Zoi output ([d884cf7](https://github.com/edlontech/mnemosyne/commit/d884cf7488651098d2f9678ce2b8fa2ed7965c4f))


### Performance Improvements

* reduce test suite from ~47s to ~5s by eliminating unnecessary sleeps ([2871078](https://github.com/edlontech/mnemosyne/commit/28710786aaf8facadb5c028999678fed3c4980e1))

## [0.1.2](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.1...mnemosyne-v0.1.2) (2026-03-23)


### Features

* add async session operations with pending ops queue ([583225c](https://github.com/edlontech/mnemosyne/commit/583225c6d14c70251687709fc27406f90d4e2b4d))
* Added Append Async function with improved concurrency ([ebe74c6](https://github.com/edlontech/mnemosyne/commit/ebe74c63ba0dec4c7cf8f80ac50fa8f41cae0f3f))
* Added function to fetch the latest top_k results ([fcfbacb](https://github.com/edlontech/mnemosyne/commit/fcfbacb6aaed1fc94b2c610e0fd1b523825a7f97))
* conditional per-hop query refinement in retrieval ([161d4f4](https://github.com/edlontech/mnemosyne/commit/161d4f4c93dd8d200ee416af1fe90b94372540d4))
* include node_ids in trajectory_committed/flushed events ([01e341b](https://github.com/edlontech/mnemosyne/commit/01e341b1d9571e169d71fb2f7fc46d8d9cd71e4a))
* incremental session commit with auto-commit and idle timeouts ([a5a3f6d](https://github.com/edlontech/mnemosyne/commit/a5a3f6d0a6692460e1db542d8ecf4b8852e99653))
* lazy progressive state derivation at extraction time ([70cdb21](https://github.com/edlontech/mnemosyne/commit/70cdb21a99f95be81190f58ec1b0d9c781ae09f1))
* notifier observability with trace structs and metadata ([c9c81ba](https://github.com/edlontech/mnemosyne/commit/c9c81ba15dd4aa31c1549e3a03290de5ed5514e7))
* per-prescription return scores in structuring pipeline ([7ae3fc4](https://github.com/edlontech/mnemosyne/commit/7ae3fc4545c43eddc27cbcfa86c216d693f520a5))
* tag normalization and deduplication in write lane ([3770a5c](https://github.com/edlontech/mnemosyne/commit/3770a5c396c6f03810fffe96aec3e6e82856f999))
* update access metadata on retrieval ([9d0c5af](https://github.com/edlontech/mnemosyne/commit/9d0c5af5f67f2395759ed281ec07554b34e9c253))


### Bug Fixes

* Emits extracting-&gt;idle on auto-commit ([b9b60b6](https://github.com/edlontech/mnemosyne/commit/b9b60b6403f0aebba2ca3a5a3ff4aa0eb1cbce71))
* Fixed implementation gaps in reasoning and confidence calc ([b2cfb45](https://github.com/edlontech/mnemosyne/commit/b2cfb45bcee1183387bb1d9447be6c290a617bf9))
* Fixed provenance edges connection ([563db7e](https://github.com/edlontech/mnemosyne/commit/563db7e4fed175fc4db497cdc7e48fba3b071ee1))
* Fixed race condition in the notifier ([464a1ec](https://github.com/edlontech/mnemosyne/commit/464a1ec13db0bd728f013f634ddbb8ab10a62018))
* Track committed step indices instead of trajectory IDs in auto-commit ([17714ce](https://github.com/edlontech/mnemosyne/commit/17714ceca24348c27542a1a7f963f0afa9cabbf1))

## [0.1.1](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.1.0...mnemosyne-v0.1.1) (2026-03-17)


### Features

* add two-lane async queue to MemoryStore for concurrent writes and maintenance ([14eedd4](https://github.com/edlontech/mnemosyne/commit/14eedd4c436445a193fe9cc35a609932446476ae))


### Bug Fixes

* Fixed dialyzer and silent errors ([268dc69](https://github.com/edlontech/mnemosyne/commit/268dc69dbaa4dc257dd8c9ed0479fa34b1521374))

## [0.1.0](https://github.com/edlontech/mnemosyne/compare/mnemosyne-v0.0.1...mnemosyne-v0.1.0) (2026-03-15)


### Features

* add adapter integration tests for SycophantLLM and BumblebeeEmbedding ([9a6004d](https://github.com/edlontech/mnemosyne/commit/9a6004d80e4d2c2c7649d828aea169486471749b))
* add concept/intent hierarchy with structured LLM extraction ([89e5c08](https://github.com/edlontech/mnemosyne/commit/89e5c08520f8cf4dfd5a4608e63813b81cc444bc))
* add full lifecycle integration test ([267a334](https://github.com/edlontech/mnemosyne/commit/267a33483ff75ba587785f767ac98b07fab0a8fb))
* add integration test CaseTemplate with Bumblebee/OpenRouter setup ([ae442cb](https://github.com/edlontech/mnemosyne/commit/ae442cbfc418e6600954f0f9996ac45621b9a676))
* add intent merging pipeline for deduplication ([4b50215](https://github.com/edlontech/mnemosyne/commit/4b5021528a80ebff6bb7d4160eeddf71474fde96))
* add Layer 1 data primitives (graph, nodes, behaviours, value functions) ([be3b1db](https://github.com/edlontech/mnemosyne/commit/be3b1db68e654d5e0de9485404e34f8d2a1ebf1e))
* add LLM adapter, unified config, and Sycophant integration ([2795346](https://github.com/edlontech/mnemosyne/commit/27953468381e416260dc0edc0d1c8fdde1d301d5))
* add OTP runtime with supervisor tree, session lifecycle, and public API ([57c95cf](https://github.com/edlontech/mnemosyne/commit/57c95cf8b4d390387db3526d12785508c375e296))
* add retrieval and reasoning pipeline ([6e0c593](https://github.com/edlontech/mnemosyne/commit/6e0c593569174e9ee53c3917d40d199e83a85f87))
* add structuring pipeline with episode tracking and knowledge extraction ([e7fd568](https://github.com/edlontech/mnemosyne/commit/e7fd56827501b658e73cab3aa7cecc465c21975a))
* add telemetry and structured logging ([1225ed4](https://github.com/edlontech/mnemosyne/commit/1225ed47731028efd07bb24343aa21ee44643bb6))
* Added Bumblebee Embedding adapter ([3becb3f](https://github.com/edlontech/mnemosyne/commit/3becb3f3f1288a0433c39b8c50e9695a8e09c467))
* Added integration tests ([e993728](https://github.com/edlontech/mnemosyne/commit/e993728705918717b2f4ac4c7f67b7f5c2bc1865))
* extend telemetry with maintenance events and repo_id metadata ([0e177b1](https://github.com/edlontech/mnemosyne/commit/0e177b10136bdb82893aa05a078246b864b1c6ce))
* graph maintenance - sibling links, semantic consolidation, and decay pruning ([02ca145](https://github.com/edlontech/mnemosyne/commit/02ca14571af09e7d9c9bb28c79598ec6f00062b8))
* implement abstraction-specificity interleaving in retrieval ([893f2e5](https://github.com/edlontech/mnemosyne/commit/893f2e5d1e36cdbb96589f2a3888fce4f03cc299))
* implement real value function scoring with metadata ([f8d5256](https://github.com/edlontech/mnemosyne/commit/f8d5256577db4f8dfdb1c9deb92c0e1e2f4fbd9c))
* multi-repo isolation with lifecycle API ([d6a139a](https://github.com/edlontech/mnemosyne/commit/d6a139aa354deacafc83c76b536c45939ef5775d))
* notifier behaviour with real-time graph events and node query API ([4af4ed1](https://github.com/edlontech/mnemosyne/commit/4af4ed110f8e580497fd957a5748e52eabaa3ad6))
* replace bare atom errors with Splode error structs ([8d735bc](https://github.com/edlontech/mnemosyne/commit/8d735bc4a988559450f10c764605e783104beb08))


### Bug Fixes

* convert integration helpers to plain module with public API ([e98d318](https://github.com/edlontech/mnemosyne/commit/e98d318b81e65189a3a09c02fbfd1bb6fe27e731))
* remove double charlist conversion, inline import, clarify error message ([d64bd34](https://github.com/edlontech/mnemosyne/commit/d64bd349b9b464b19981cc7979f580be299ab35b))
* split adapter tests, fix model prefix, add timeouts ([124ecc9](https://github.com/edlontech/mnemosyne/commit/124ecc90f383c406d51b4166b382bd37e359910b))
* strengthen lifecycle test assertions ([6707017](https://github.com/edlontech/mnemosyne/commit/6707017af5db76354a6468b37211ea5651c91947))
* use separate [@moduletag](https://github.com/moduletag) declarations instead of list ([b2b8487](https://github.com/edlontech/mnemosyne/commit/b2b84874a9cbc9a4b5fdfdf235471c537e24f5eb))


### Continuous Integration

* Fixed release-action ([c553ada](https://github.com/edlontech/mnemosyne/commit/c553ada943c4694c0ade77b18e92817bdc842595))
