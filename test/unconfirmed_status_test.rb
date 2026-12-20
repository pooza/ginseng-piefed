require 'webmock/test_unit'

module Ginseng
  module Piefed
    # 公開だと確認できない投稿のクリップ (#30)。
    #
    # ⚠ 偽の URI ではなく、本物の `TootURI` / `NoteURI` に HTTP の応答だけを差し替えて測る。
    # 例外がどの形（状態・本文）で届くかは、取得側の gem で決まるため。
    class UnconfirmedStatusTest < TestCase
      TOOT = 'https://mstdn.example.com/@a/1'.freeze
      NOTE = 'https://misskey.example.com/notes/9abc'.freeze

      def setup
        WebMock.disable_net_connect!
        @posted = stub_request(:post, %r{\Ahttps://piefed\.example\.com/}).to_return(status: 200, body: '{}')
        @service = Service.new(url: 'https://piefed.example.com/c/hoge', community: 1)
        @service.instance_variable_set(:@jwt, 'jwt')
        @warned = []
        warned = @warned
        logger = Object.new
        logger.define_singleton_method(:warn) {|message| warned.push(message)}
        @service.instance_variable_set(:@logger, logger)
      end

      def teardown
        WebMock.reset!
        WebMock.allow_net_connect!
      end

      def test_hidden_toot_is_skipped
        fetched = stub_toot(404, {error: 'Record not found'})

        assert_skipped(toot)
        assert_requested(fetched, times: 1)
      end

      def test_hidden_note_is_skipped
        ['NO_SUCH_NOTE', 'CONTENT_RESTRICTED_BY_USER', 'CONTENT_RESTRICTED_BY_SERVER'].each do |code|
          stub_note(400, {error: {message: 'hidden', code:, kind: 'client'}})

          assert_skipped(note, code)
        end
      end

      # 🔴 **やり直せば通りうる失敗・こちらの誤りは、黙って飛ばさない。** 401 / 403 は、サーバーが匿名の
      # 取得そのものを断っている形（設定の問題）なので、これも例外のまま。
      def test_other_failures_are_raised
        [400, 401, 403, 410, 422].each do |status|
          stub_toot(status, {error: 'failed'})

          assert_raised(toot, status)
        end
        [{error: {code: 'INVALID_PARAM'}}, {error: 'NO_SUCH_NOTE'}, ['NO_SUCH_NOTE'], 'NO_SUCH_NOTE'].each do |body|
          stub_note(400, body)

          assert_raised(note, body.inspect)
        end
        stub_note(403, {error: {code: 'NO_SUCH_NOTE'}})

        assert_raised(note, 'コードが合っても状態が違う')
      end

      # ⚠ 応答を持たない失敗は、文言の末尾が 404 でも飛ばさない（`source_status` は文言も読む）。
      def test_failure_without_response_is_raised
        uri = toot
        uri.define_singleton_method(:public?) {raise Ginseng::GatewayError, 'connection refused 404'}

        assert_raised(uri)
      end

      def test_public_toot_is_posted
        stub_toot(200, {id: '1', visibility: 'public', content: '本文'})

        @service.clip(url: toot)

        assert_requested(@posted, times: 1)
        assert_empty(@warned)
      end

      private

      def assert_skipped(uri, label = nil)
        @warned.clear

        assert_nil(@service.clip(url: uri), label)
        assert_not_requested(@posted)
        assert_equal(['not found or not public'], @warned.map {|v| v[:message]}, label)
        assert_equal(uri.to_s, @warned.first[:url])
      end

      def assert_raised(uri, label = nil)
        @warned.clear

        assert_raise(Ginseng::GatewayError, label.to_s) {@service.clip(url: uri)}
        assert_not_requested(@posted)
        assert_empty(@warned, label.to_s)
      end

      # ⚠ 検証は DNS を引くので外す。
      def toot
        uri = Ginseng::Fediverse::TootURI.parse(TOOT)
        uri.define_singleton_method(:host_validator) {nil}
        return uri
      end

      def note
        uri = Ginseng::Fediverse::NoteURI.parse(NOTE)
        uri.define_singleton_method(:host_validator) {nil}
        return uri
      end

      def stub_toot(status, body)
        return stub_json(:get, 'https://mstdn.example.com/api/v1/statuses/1', status, body)
      end

      def stub_note(status, body)
        return stub_json(:post, 'https://misskey.example.com/api/notes/show', status, body)
      end

      def stub_json(method, url, status, body)
        return stub_request(method, url)
            .to_return(status:, body: body.to_json, headers: {'Content-Type' => 'application/json'})
      end
    end
  end
end
