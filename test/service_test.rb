module Ginseng
  module Piefed
    class ServiceTest < TestCase
      class StubHTTP < Ginseng::HTTP; end

      module StubPackage
        include Package

        def http_class
          return StubHTTP
        end
      end

      class StubService < Service
        include StubPackage
      end

      def setup
        @host = Config.instance['/piefed/hosts/default']
        @service = Service.new(url: "https://#{@host}/c/hoge")
      end

      # ⚠ 実際の PieFed には繋がない。login / clip / communities は HTTP の `post` / `get` を
      # 差し替えて測る（サーバーと資格情報が要るので CI では回せない）。
      def test_api_version
        assert_equal(Config.instance['/piefed/api/version'], @service.api_version)
      end

      # ⚠ 期待値は literal で書く（config から作ると、params を無視しても緑になる）。
      def test_api_version_from_params
        assert_equal('v2', Service.new(url: "https://#{@host}/", api_version: 'v2').api_version)
        assert_equal('v2', Service.new('url' => "https://#{@host}/", 'api_version' => 'v2').api_version)
        assert_equal('1.0.alpha_2', Service.new(url: "https://#{@host}/", api_version: '1.0.alpha_2').api_version)
      end

      def test_api_version_falls_back_to_config
        [nil, ''].each do |version|
          service = Service.new(url: "https://#{@host}/", api_version: version)

          assert_equal(Config.instance['/piefed/api/version'], service.api_version)
        end
      end

      def test_api_version_rejects_path_segments
        ['..', '.', '../v2', 'v2/../../admin', 'a/b', 'v2?x=1', 'v2#x', ' v2', 'v2%2F'].each do |version|
          service = Service.new(url: "https://#{@host}/", api_version: version)

          assert_raises(Ginseng::ConfigError, version) {service.api_version}
        end
      end

      # 🔴 要求のパスに params の版が実際に載ることを、HTTP の出口で測る。⚠ `login` で測る
      # （`clip` / `communities` も同じ `api_version` からパスを作る）。
      # ⚠ config の値も同じ規則で見る。⚠ 期待値は literal。
      def test_api_version_rejects_bad_config
        service = Service.new(url: "https://#{@host}/")
        service.instance_variable_set(:@config, {'/piefed/api/version' => '../admin'})

        assert_raises(Ginseng::ConfigError) {service.api_version}

        # ⚠ params に版があれば config の値は使わない（検査もしない）。
        service = Service.new(url: "https://#{@host}/", api_version: 'v3')
        service.instance_variable_set(:@config, {'/piefed/api/version' => '../admin'})

        assert_equal('v3', service.api_version)
      end

      # ⚠ 形の誤りは `login` でも `ConfigError` のまま（`AuthError` に包まない）。2 回目も同じ。
      def test_bad_api_version_is_not_an_auth_error
        service = Service.new(url: "https://#{@host}/", api_version: '../x', user: 'u', password: 'p')
        posted = 0
        service.http.define_singleton_method(:post) {|*| posted += 1}

        2.times {assert_raises(Ginseng::ConfigError) {service.login}}
        assert_equal(0, posted)
      end

      def test_api_version_reaches_the_request_path
        service = Service.new(url: "https://#{@host}/", api_version: 'v9')
        paths = []
        service.http.define_singleton_method(:post) do |path, *|
          paths.push(path)
          raise Ginseng::GatewayError, 'stop'
        end
        assert_raises(Ginseng::GatewayError) {service.login}

        assert_equal(['/api/v9/user/login'], paths)
      end

      def test_uri
        assert_equal(@host, @service.uri.host)
        assert_equal('https', @service.uri.scheme)
      end

      # ⚠⚠ **既定を literal で固定する (#15)。** `assert_equal(http_class, ...)` は
      # **両辺が同じ `http_class` から出る**ので、差し替えても緑のまま
      # （リリース前レビューの観点③。実測で別クラスへ替えても 0 failures だった）。
      def test_http
        assert_instance_of(Ginseng::HTTP, @service.http)
      end

      # 🔴 **並んだスレッドがそれぞれログインしない (#32)。**
      # ⚠ 通信しない形で測る — HTTP の `post` を、遅い応答に差し替える。
      def test_login_is_done_once_across_threads
        service = Service.new(url: "https://#{@host}/c/hoge", user: 'user', password: 'secret')
        calls = Queue.new
        service.http.define_singleton_method(:post) do |*|
          calls.push(true)
          sleep(0.1)
          next {'jwt' => 'jwt'}
        end
        Array.new(4) {Thread.new {service.login}}.each(&:join)

        assert_equal(1, calls.size)
        assert_equal('jwt', service.instance_variable_get(:@jwt))
      end

      # 🔴 **失敗しても、待っていたスレッドはログインし直さない (#36)。**
      def test_login_failure_is_shared_across_threads
        [
          proc {raise Ginseng::GatewayError, 'Bad response 429'},
          proc {{}},
          proc {{'jwt' => ''}},
          proc {{'jwt' => 123}},
          proc {{'jwt' => "abc\r\nX-Evil: 1"}},
        ].each do |reply|
          service, calls = stub_login(reply)
          results = Array.new(4) {Thread.new {login_result(service)}}.map(&:value)

          assert_equal(1, calls.size)
          assert(results.all?(Ginseng::GatewayError))
          assert_nil(service.instance_variable_get(:@jwt))
        end
      end

      # 🔴 **失敗を何でも `AuthError`（403）に包まない (#40)。** 包むのは PieFed が資格情報を
      # 拒んだ状態（400 / 401 / 403 / 422）だけ。⚠ 期待値は literal（どの状態がどちらへ行くか）。
      # ⚠ 404 / 425 も包まない（0.8.0 のリリース前レビュー。口が無い・core が再送する一時的な失敗）。
      def test_login_errors_keep_their_kind
        {
          400 => Ginseng::AuthError,
          401 => Ginseng::AuthError,
          403 => Ginseng::AuthError,
          422 => Ginseng::AuthError,
          302 => Ginseng::GatewayError,
          404 => Ginseng::GatewayError,
          408 => Ginseng::GatewayError,
          425 => Ginseng::GatewayError,
          429 => Ginseng::GatewayError,
          500 => Ginseng::GatewayError,
          503 => Ginseng::GatewayError,
        }.each do |code, expected|
          service, = stub_login(proc {raise gateway_error(code)})
          error = login_result(service)

          assert_instance_of(expected, error, code)
          assert_equal("Bad response #{code}", error.message)
        end
      end

      # 🔴 **応答を持たない失敗は、message の数字で振り分けない（0.8.0 のリリース前レビュー）。**
      # `source_status` は応答が無いと message の末尾の 3 桁を読む。
      def test_login_errors_without_response_are_not_auth_errors
        ['Bad response 401', 'connect(2) for "piefed.example" port 403', 'Net::OpenTimeout'].each do |message|
          service, = stub_login(proc {raise Ginseng::GatewayError, message})

          assert_instance_of(Ginseng::GatewayError, login_result(service), message)
        end
      end

      # ⚠ 覚えた失敗を、呼び出し側の `rescue` の中で上げ直しても、無関係な例外を `cause` に付けない。
      def test_remembered_login_error_does_not_pick_up_a_cause
        service, = stub_login(proc {raise gateway_error(503)})
        login_result(service)
        error = begin
          raise ArgumentError, 'unrelated'
        rescue ArgumentError
          login_result(service)
        end

        assert_instance_of(Ginseng::GatewayError, error)
        assert_nil(error.cause)
      end

      # ⚠ 包んだときは元のクラスが `source_class` に残る（ログで辿れる）。
      def test_rejected_login_keeps_the_source_class
        service, = stub_login(proc {raise gateway_error(401)})
        error = login_result(service)

        assert_instance_of(Ginseng::AuthError, error)
        assert_equal('Ginseng::GatewayError', error.source_class)
        assert_equal(403, error.status)
      end

      # ⚠⚠ **こちらの不具合は包まない (#40)。** 403 に化けると、誰も気づかない。
      def test_login_does_not_wrap_bugs
        service, = stub_login(proc {nil.gsub})

        assert_instance_of(NoMethodError, login_result(service))
      end

      # 🔴 **失敗したら、このインスタンスではログインし直さない (#39)。** 利用側はエントリごとに
      # `login` を呼ぶ（tomato-shrieker の `Parallel.each`）。0.5.0 は待っていた間だけ共有したので、
      # 失敗した本人が次のエントリでロックを取り直し、ほとんど減らなかった。
      def test_login_failure_is_remembered
        service, calls = stub_login(proc {raise Ginseng::GatewayError, 'Bad response 429'})
        entries = Queue.new
        12.times {entries.push(true)}
        threads = Array.new(4) do
          Thread.new do
            results = []
            loop do
              entries.pop(true)
              results.push(login_result(service))
            rescue ThreadError
              break results
            end
          end
        end
        results = threads.flat_map(&:value)

        assert_equal(12, results.size)
        assert(results.all?(Ginseng::GatewayError))
        assert_equal(1, calls.size)
      end

      # 🔴 **JSON でない応答の本文から JWT を読まない (#30)。** `HTTParty::Response#[]` は
      # 中身へ委譲するので、文字列の本文では `String#[]` になる。
      def test_login_rejects_non_json_response
        body = '<html>login with jwt</html>'
        request = HTTParty::Request.new(Net::HTTP::Post, 'https://piefed.example/')
        response = HTTParty::Response.new(request, Net::HTTPOK.new('1.1', '200', 'OK'), -> {body}, body:)
        service, = stub_login(proc {response})

        assert_instance_of(Ginseng::GatewayError, login_result(service))
        assert_nil(service.instance_variable_get(:@jwt))
      end

      # 🔴 **壊れた JSON の本文を例外に載せない。** `JSON::ParserError` は入力を含む。
      def test_login_hides_unreadable_response
        body = '{"jwt": "JWT-SECRET", broken'
        request = HTTParty::Request.new(Net::HTTP::Post, 'https://piefed.example/', format: :json)
        raw = Net::HTTPOK.new('1.1', '200', 'OK')
        raw['content-type'] = 'application/json'
        response = HTTParty::Response.new(request, raw, -> {HTTParty::Parser.call(body, :json)}, body:)
        service, = stub_login(proc {response})
        error = login_result(service)

        assert_instance_of(Ginseng::GatewayError, error)
        refute_includes(error.message, 'JWT-SECRET')
        # ⚠⚠ `cause` にも載せない（`JSON::ParserError` の message は入力を含む）。
        assert_nil(error.cause)
      end

      # ⚠⚠ **中断された試行は失敗として覚えない。** 中断（`Exception` 系）は `rescue` を通らない。
      def test_login_after_interrupted_attempt
        interrupt = Class.new(Exception) # rubocop:disable Lint/InheritException
        replies = Queue.new
        replies.push(proc {raise interrupt})
        replies.push(proc {{'jwt' => 'jwt'}})
        service, calls = stub_login(proc {replies.pop.call})

        owner = Thread.new do
          service.login
        rescue interrupt
          :interrupted
        end
        sleep(0.03)
        waiter = Thread.new {login_result(service)}

        assert_equal(:interrupted, owner.value)
        assert_equal(:ok, waiter.value)
        assert_equal(2, calls.size)
      end

      # 🔴 **資格情報を出さない (#35)。** 既定の `inspect` / `as_json` は ivar を並べる。
      def test_inspect_and_json_hide_credentials
        service = Service.new(url: "https://#{@host}/c/hoge", user: 'user', password: 'pw-SECRET')
        service.instance_variable_set(:@jwt, 'JWT-SECRET')

        [service.inspect, service.to_json, {service:}.to_json].each do |dumped|
          assert_includes(dumped, @host)
          refute_includes(dumped, 'pw-SECRET')
          refute_includes(dumped, 'JWT-SECRET')
        end
        assert_equal({'host' => @host, 'user' => 'user'}, service.as_json)
      end

      # 公開でないトゥートのクリップは、例外にせず投稿もしない。
      # ⚠ 通信しない形で測る — ログイン済みにし、トゥートの URI と HTTP を差し替える。
      def test_clip_skips_non_public_status
        service = Service.new(url: "https://#{@host}/c/hoge", community: 1)
        service.instance_variable_set(:@jwt, 'jwt')
        status = Object.new
        status.define_singleton_method(:valid?) {true}
        status.define_singleton_method(:public?) {false}
        status.define_singleton_method(:to_s) {'https://mstdn.example.com/@a/1'}
        service.define_singleton_method(:create_status_uri) {|_src| status}
        posted = []
        service.http.define_singleton_method(:post) {|*args| posted.push(args)}

        assert_nil(service.clip(url: 'https://mstdn.example.com/@a/1'))
        assert_empty(posted)
      end

      # 公開のトゥートは、URI を 1 回だけ解決し、同じものから本文を補完して投稿する。
      # ⚠ 解決し直すと `fetch_status` が 2 回走る（`TootURI#toot` のメモ化はオブジェクト単位）。
      def test_clip_resolves_status_uri_once
        service = Service.new(url: "https://#{@host}/c/hoge", community: 1)
        service.instance_variable_set(:@jwt, 'jwt')
        status = Object.new
        status.define_singleton_method(:valid?) {true}
        status.define_singleton_method(:public?) {true}
        status.define_singleton_method(:subject) {'件名'}
        status.define_singleton_method(:to_s) {'https://mstdn.example.com/@a/1'}
        resolved = 0
        service.define_singleton_method(:create_status_uri) do |_src|
          resolved += 1
          status
        end
        posted = []
        service.http.define_singleton_method(:post) {|*args| posted.push(args)}

        service.clip(url: 'https://mstdn.example.com/@a/1')

        assert_equal(1, resolved)
        assert_equal(1, posted.size)
        assert_equal('件名', posted.first.last[:body][:title])
        assert_equal('https://mstdn.example.com/@a/1', posted.first.last[:body][:url])
      end

      # 🔴 **空のタイトルで投稿しない (#31)。** 本文の無い Misskey ノートは要約が `''`。
      # 要約が空白だけのときも同じ。⚠ 代わりに投稿の URL を使う。
      def test_clip_falls_back_to_the_status_url
        ['', " \n\t"].each do |subject|
          service, posted = clip_service
          status = stub_status('https://misskey.example.com/notes/9abc', subject:)
          service.define_singleton_method(:create_status_uri) {|_src| status}

          service.clip(url: 'https://misskey.example.com/notes/9abc')

          assert_equal('https://misskey.example.com/notes/9abc', posted.last.last[:body][:title])
        end
      end

      # ⚠ 要約と URL は `/piefed/subject/max_length`（50）で切り詰める（50 字＋`…`）。`name` は切り詰めない（従来どおり）。
      def test_clip_title_truncation
        long_subject = 'あ' * 60
        long_url = "https://misskey.example.com/notes/#{'9' * 60}"
        long_name = 'い' * 60
        [
          [{subject: long_subject}, {}, "#{'あ' * 50}…"],
          [{subject: ''}, {}, "#{long_url[0, 50]}…"],
          [{subject: long_subject}, {name: long_name}, long_name],
        ].each do |status_args, body, expected|
          service, posted = clip_service
          status = stub_status(long_url, **status_args)
          service.define_singleton_method(:create_status_uri) {|_src| status}

          service.clip(url: long_url, **body)

          assert_equal(expected, posted.last.last[:body][:title])
        end
      end

      # ⚠ `name` があれば要約を訊かない（従来どおり）。前後の空白は落とす。
      def test_clip_prefers_name
        service, posted = clip_service
        status = stub_status('https://mstdn.example.com/@a/1', subject: '件名')
        status.define_singleton_method(:subject) {raise 'must not be asked'}
        service.define_singleton_method(:create_status_uri) {|_src| status}

        service.clip(url: 'https://mstdn.example.com/@a/1', name: " 名前\n付き ")

        assert_equal('名前 付き', posted.last.last[:body][:title])
      end

      # 🔴 **タイトルが作れなければ `RequestError` で、投稿しない (#31)。** 0.7.0 までは
      # `nil.gsub` の `NoMethodError` だった。⚠ 投稿でない URL（Pleroma の `/objects/…`）も同じ。
      def test_clip_without_any_title_is_a_request_error
        [{}, {url: nil}, {url: 'https://pleroma.example.com/objects/1'}, {name: ' '}].each do |body|
          service, posted = clip_service

          assert_raises(Ginseng::RequestError, body.inspect) {service.clip(body)}
          assert_empty(posted)
        end
      end

      # 🔴 **userinfo を公開の投稿に載せない (#31)。** `url` と本文の `via:` に出ていた。
      # ⚠ 文字列で渡しても、オブジェクトで渡しても外れる。渡したオブジェクトは変えない。
      def test_clip_strips_userinfo
        service, posted = clip_service
        given = OwnTootURI.parse('https://u:SECRET@mstdn.example.com/@a/1')
        [given, 'https://u:SECRET@mstdn.example.com/@a/2'].each do |url|
          service.define_singleton_method(:clippable?) {|_uri| true}
          service.define_singleton_method(:clip_title) {|_name, _uri| '件名'}

          service.clip(url:)

          body = posted.last.last[:body]

          refute_includes(body.to_s, 'SECRET')
          assert_match(%r{\Ahttps://mstdn\.example\.com/@a/[12]\z}, body[:url])
        end
        assert_equal('https://u:SECRET@mstdn.example.com/@a/1', given.to_s)
      end

      # 🔴 **クエリとフラグメントも公開の投稿に載せない (#54)。** タイトルを URL で補うときも同じ。
      # ⚠ 片方だけ付いた形も見る。渡したオブジェクトは変えない。
      def test_clip_strips_query_and_fragment
        service, posted = clip_service
        service.define_singleton_method(:clippable?) {|_uri| true}
        suffixes = ['?token=SECRET', '#SECRET', '?token=SECRET#SECRET']
        {
          'https://mstdn.example.com/@a/1' => OwnTootURI,
          'https://misskey.example.com/notes/9abc' => OwnNoteURI,
        }.each do |url, klass|
          suffixes.each do |suffix|
            given = klass.parse("#{url}#{suffix}")
            given.define_singleton_method(:subject) {''}

            service.clip(url: given)

            body = posted.last.last[:body]

            assert_equal(url, body[:url])
            assert_equal("via: #{url}", body[:body])
            refute_includes(body[:title], 'SECRET')
            assert_equal("#{url}#{suffix}", given.to_s)

            service.clip(url: given.to_s, name: '件名')

            assert_equal(url, posted.last.last[:body][:url])
          end
        end
      end

      # ⚠ 外すのは複製で、サブクラス（利用側の上書き）は保たれる（#27 を崩さない）。
      def test_create_status_uri_keeps_the_class_when_stripping_userinfo
        service = Service.new(url: "https://#{@host}/c/hoge", community: 1)
        uri = service.send(:create_status_uri, OwnTootURI.parse('https://u:p@mstdn.example.com/@a/1'))

        assert_instance_of(OwnTootURI, uri)
        assert_nil(uri.userinfo)
        assert_nil(uri.host_validator)

        # ⚠ 特異メソッドの上書きと ivar も持ち越す（`dup` では落ちる）。
        given = Ginseng::Fediverse::TootURI.parse('https://u:p@mstdn.example.com/@a/1')
        given.define_singleton_method(:host_validator) {nil}
        given.instance_variable_set(:@memo, :kept)
        uri = service.send(:create_status_uri, given)

        assert_nil(uri.userinfo)
        assert_nil(uri.host_validator)
        assert_equal(:kept, uri.instance_variable_get(:@memo))
        assert_nil(service.send(:create_status_uri, 'https://u:p@misskey.example.com/notes/9abc').userinfo)
      end

      # ⚠ 利用側を模す。**自前のサブクラスで、検証の口を上書きしている。**
      class OwnTootURI < Ginseng::Fediverse::TootURI
        def host_validator
          return nil
        end
      end

      class OwnNoteURI < Ginseng::Fediverse::NoteURI
        def host_validator
          return nil
        end
      end

      # 🔴🔴 **渡された `TootURI` / `NoteURI` を作り直さない (#27)。** ⚠⚠ 文字列へ戻して
      # gem のクラスで作り直すと、利用側のサブクラスの上書き（`host_validator`）が黙って外れる。
      def test_clip_keeps_the_given_status_uri_object
        service = Service.new(url: "https://#{@host}/c/hoge", community: 1)
        service.instance_variable_set(:@jwt, 'jwt')
        posted = []
        service.http.define_singleton_method(:post) {|*args| posted.push(args)}
        [
          OwnTootURI.parse('https://mstdn.example.com/@a/1'),
          OwnNoteURI.parse('https://misskey.example.com/notes/9abc'),
        ].each do |uri|
          asked = []
          uri.define_singleton_method(:public?) {asked.push(:public?) && true}
          uri.define_singleton_method(:subject) {asked.push(:subject) && '件名'}

          service.clip(url: uri)

          assert_equal([:public?, :subject], asked, uri.class.name)
          assert_equal(uri.to_s, posted.last.last[:body][:url])
        end
      end

      # ⚠ 文字列を渡す利用側は従来どおり（gem のクラスで作る）。
      # ⚠ `valid?` でないオブジェクトも作り直す — `TootURI` として渡されたノートの URL。
      def test_create_status_uri_parses_anything_else
        service = Service.new(url: "https://#{@host}/c/hoge", community: 1)

        toot = service.send(:create_status_uri, 'https://mstdn.example.com/@a/1')
        note = service.send(:create_status_uri,
          OwnTootURI.parse('https://misskey.example.com/notes/9abc'))

        assert_instance_of(Ginseng::Fediverse::TootURI, toot)
        assert_instance_of(Ginseng::Fediverse::NoteURI, note)
        # ⚠ `valid?` を持つだけのもの（素の `Ginseng::URI`）は通さない。`public?` が無い。
        assert_instance_of(Ginseng::Fediverse::TootURI,
          service.send(:create_status_uri, Ginseng::URI.parse('https://mstdn.example.com/@a/1')))
        assert_nil(service.send(:create_status_uri, 'https://example.com/'))
      end

      # ⚠⚠ **利用側が `http_class` を差し替えた形で測る (#15)。**
      # 🔴 既定では `http_class` も直書きの `HTTP` も同じ `Ginseng::HTTP` に解決される
      # ので、**素の `Service` を見ているだけでは直書きに気づけない**。
      # ⚠ 形は「利用側が `include Package` を書いたとき」— 🔴 `tomato-shrieker` の
      # `PiefedShrieker` は**まだ書いていない**（他の Shrieker 5 本は書いている）。
      def test_http_class_is_honored
        assert_instance_of(StubHTTP, StubService.new(url: "https://#{@host}/c/hoge").http)
      end

      private

      # HTTP の `post` を、少し待ってから `reply` を返す（または上げる）ものに差し替える。
      def stub_login(reply)
        service = Service.new(url: "https://#{@host}/c/hoge", user: 'user', password: 'secret')
        calls = Queue.new
        service.http.define_singleton_method(:post) do |*|
          calls.push(true)
          sleep(0.1)
          next reply.call
        end
        return service, calls
      end

      # 応答つきの `GatewayError`（core の `bad_response!` と同じく `response` を持つ）。
      def gateway_error(code)
        error = Ginseng::GatewayError.new("Bad response #{code}")
        error.response = Struct.new(:code, :body).new(code, '')
        return error
      end

      # ログイン済みで、`post` を記録する（通信しない）。
      def clip_service
        service = Service.new(url: "https://#{@host}/c/hoge", community: 1)
        service.instance_variable_set(:@jwt, 'jwt')
        posted = []
        service.http.define_singleton_method(:post) {|*args| posted.push(args)}
        return service, posted
      end

      def stub_status(url, subject:)
        status = Object.new
        status.define_singleton_method(:valid?) {true}
        status.define_singleton_method(:public?) {true}
        status.define_singleton_method(:subject) {subject}
        status.define_singleton_method(:to_s) {url}
        return status
      end

      def login_result(service)
        service.login
        return :ok
      rescue => e
        return e
      end
    end
  end
end
