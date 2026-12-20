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
        codes = ['NO_SUCH_NOTE', 'CONTENT_RESTRICTED_BY_USER', 'CONTENT_RESTRICTED_BY_SERVER', 'SIGNIN_REQUIRED']
        codes.each do |code|
          stub_note(400, {error: {message: 'hidden', code:, kind: 'client'}})

          assert_skipped(note, code)
        end
      end

      # ⚠ **やり直せば通りうる失敗・こちらの誤りは、黙って飛ばさない。** 401 / 403 は、サーバーが匿名の
      # 取得そのものを断っている形（設定の問題）なので、これも例外のまま。
      def test_other_failures_are_raised
        [302, 400, 401, 403, 408, 410, 422, 425, 429, 500, 503].each do |status|
          stub_toot(status, {error: 'failed'})

          error = assert_raised(toot, status)

          assert_equal(status, error.response&.code, '応答を持ったまま上がる')
        end
        [{error: {code: 'INVALID_PARAM'}}, {error: 'NO_SUCH_NOTE'}, ['NO_SUCH_NOTE'], 'NO_SUCH_NOTE'].each do |body|
          stub_note(400, body)

          assert_raised(note, body.inspect)
        end
        stub_note(403, {error: {code: 'NO_SUCH_NOTE'}})

        assert_raised(note, 'コードが合っても状態が違う')
      end

      def test_timeout_is_raised
        stub_request(:get, 'https://mstdn.example.com/api/v1/statuses/1').to_timeout

        assert_raised(toot)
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

      # 🔴 **PieFed 側の 404 は飛ばさない。** 投稿の失敗が黙って消える。
      def test_not_found_from_piefed_is_raised
        stub_toot(200, {id: '1', visibility: 'public', content: '本文'})
        stub_request(:post, %r{\Ahttps://piefed\.example\.com/}).to_return(status: 404, body: '{}')

        assert_raise(Ginseng::GatewayError, '投稿') {@service.clip(url: toot)}

        @service.instance_variable_set(:@jwt, nil)

        assert_raise(Ginseng::GatewayError, 'ログイン') {@service.clip(url: toot)}
        assert_empty(@warned)
      end

      # ⚠ 取得できて非公開と分かった投稿は、確認できない投稿と文言を分ける。
      def test_unlisted_toot_is_skipped
        stub_toot(200, {id: '1', visibility: 'unlisted', content: '本文'})

        assert_skipped(toot, nil, message: 'not public')
      end

      private

      def assert_skipped(uri, label = nil, message: 'not found or not public')
        @warned.clear

        assert_nil(@service.clip(url: uri), label)
        assert_not_requested(@posted)
        expected = {clipper: 'Ginseng::Piefed::Service', method: :clip, message:, url: uri.to_s}

        assert_equal([expected], @warned, label)
      end

      def assert_raised(uri, label = nil)
        @warned.clear

        error = assert_raise(Ginseng::GatewayError, label.to_s) {@service.clip(url: uri)}

        assert_not_requested(@posted)
        assert_empty(@warned, label.to_s)
        return error
      end

      def toot
        return offline(Ginseng::Fediverse::TootURI.parse(TOOT))
      end

      def note
        return offline(Ginseng::Fediverse::NoteURI.parse(NOTE))
      end

      # ⚠ ホストの検証は DNS を引くので外す。再送は待ち時間が長いので 1 回で諦めさせる。
      def offline(uri)
        uri.define_singleton_method(:host_validator) {nil}
        uri.service.http.retry_limit = 1
        return uri
      end

      def stub_toot(status, body)
        return stub_json(:get, 'https://mstdn.example.com/api/v1/statuses/1', status, body)
      end

      def stub_note(status, body)
        return stub_json(:post, 'https://misskey.example.com/api/notes/show', status, body)
      end

      def stub_json(method, url, status, body)
        headers = {'Content-Type' => 'application/json'}
        return stub_request(method, url).to_return(status:, body: body.to_json, headers:)
      end
    end
  end
end
