module Ginseng
  module Piefed
    class Service
      include Package

      attr_reader :http

      JWT_PATTERN = /\A[A-Za-z0-9_.-]+\z/
      API_VERSION_PATTERN = /\A[A-Za-z0-9_-][A-Za-z0-9_.-]*\z/

      # `login` で PieFed が資格情報を拒んだとみなす状態 (#40)。⚠ 許す側を並べる（`login_error`）。
      CREDENTIAL_STATUSES = [400, 401, 403, 422].freeze

      # Misskey が、匿名には見せられないノート・無いノートに返すコード (#30)。状態はどれも 400。
      # ⚠ `SIGNIN_REQUIRED` は古い版のもの。2025-09 に `CONTENT_RESTRICTED_BY_*` の 2 つへ分かれた。
      HIDDEN_NOTE_CODES = [
        'NO_SUCH_NOTE',
        'CONTENT_RESTRICTED_BY_USER',
        'CONTENT_RESTRICTED_BY_SERVER',
        'SIGNIN_REQUIRED',
      ].freeze

      def initialize(params = {})
        @params = params.deep_symbolize_keys
        @logger = logger_class.new
        @config = config_class.instance
        @login_mutex = Mutex.new
        # ⚠⚠ **`HTTP` と直に書かない (#15)。** 字面どおり `Ginseng::HTTP` に解決される
        # ので、**利用側が `http_class` を差し替えても黙って無視される**。
        # ⚠ 差が出るのは `logger_class` / `config_class` / `environment_class` の側 —
        # 実測で `tomato-shrieker` の PieFed 宛は、**利用側が足したマスク（`auth`）と
        # `/http/retry/limit`（3）と User-Agent** が掛かっていなかった。
        # ⚠⚠ **syslog のプログラム名は変わらない**（`Syslog::Logger` の `@@syslog ||=`
        # はプロセスに 1 つで、最初に開いた名前に固定される）。
        # 🔴 **`tomato-shrieker` の `PiefedShrieker` は `include Package` を書いて
        # いない**ので、いまの利用側 2 本ではこの修正は no-op。向こうが 1 行足して
        # 初めて効く。⚠ `Ginseng::Piefed::HTTP` は無いので**既定は変わらない**。
        #
        # 🔴🔴 **資格情報を運ぶ要求ではリダイレクトを追わない (#17)。** `clip` /
        # `communities` は `Authorization: Bearer` を、`login` はパスワードを本文に
        # 載せる。⚠⚠ HTTParty の既定は追従で、ホストをまたいで外すのは `basic_auth`
        # だけ — **307 / 308 は本文ごと別ホストへ POST し直す**。
        # ⚠ 3xx は `GatewayError` になる（`login` でも。#40）。宛先は設定された
        # PieFed 1 つなので、3xx が来た時点で相手が違う。
        # ⚠ `guard_redirects!` は 2.0.0 より古い core には無いので、床を gemspec に持つ。
        @http = http_class.new.guard_redirects!
        @http.base_uri = uri
        @logger.info(clipper: self.class.to_s, method: __method__, url: uri.to_s)
      end

      # 宛先ごとに API の版を持てる (#47)。1 つのアプリが複数の PieFed へ投稿すると、
      # サーバーごとに版が違いうる。⚠ `params` に無い（nil・空文字）ときは従来どおり config の値。
      # ⚠ 空文字を既定へ倒すのは、そのままだとパスが `/api//post` になるため。
      #
      # ⚠⚠ **パスに埋め込むので形を検査する。** `/` や `..` が入ると、同じホストの別の口へ
      # 資格情報（`clip` / `communities` は Bearer、`login` はパスワード）を載せたまま届く。
      # ⚠ 先頭を `.` にさせないので `.` / `..` のセグメントにはならない。⚠ config の値も同じ規則で
      # 見る（口ごとに規則を分けない）。⚠ 形に合わなければ `ConfigError`（`login` でも `AuthError` に
      # 包まない）。
      def api_version
        version = @params[:api_version].to_s
        version = @config['/piefed/api/version'].to_s if version.empty?
        return version if version.match?(API_VERSION_PATTERN)
        raise Ginseng::ConfigError, "invalid PieFed API version: #{version.inspect}"
      end

      def uri
        @uri ||= Ginseng::URI.parse("https://#{Ginseng::URI.parse(@params[:url]).host}")
        return @uri
      end

      def username
        return @params[:user]
      end

      def password
        return @params[:password].decrypt rescue @params[:password]
      end

      # 🔴 **同時に何度もログインしない (#32)。** 利用側は 1 つのインスタンスを複数のスレッドで
      # 使う（tomato-shrieker の `Parallel.each`）。`@jwt` が入る前に並んだスレッドが、それぞれ
      # ログインしていた。⚠ 取った後にもう一度 `@jwt` を見る（待っていた側は通信しない）。
      #
      # 🔴 **失敗したら、このインスタンスではログインし直さない (#36 / #39)。** 待っていたスレッドが
      # ロックを取るたびにログインし直し、待ち時間が「HTTP の締切 × 再試行 × スレッド数」まで直列に
      # 伸びていた（PieFed が落ちている・429 を返しているときに、直列に 4 回叩く）。
      # ⚠⚠ **待っていた間だけ共有する形（0.5.0）では足りなかった (#39)。** 利用側はエントリごとに
      # `login` を呼ぶので、失敗した本人が次のエントリでロックを取り直し、ほとんど減らなかった
      # （実測 12 回 → 9 回。Ruby の Mutex は FIFO でない）。
      # 🔴 **寿命の長いインスタンスでは、一度の失敗でずっとログインできなくなる。** いまの利用側は
      # どちらも短い（tomato-shrieker は run ごと、mulukhiya-toot-proxy はジョブ・リクエストごとに
      # 作り直す）。長く持つ利用側が出たら、覚える期間を区切る。
      #
      # 🔴 **失敗を何でも `AuthError`（403）に包まない (#40)。** 0.7.0 までは 503・タイムアウト・
      # こちらの不具合（`NoMethodError`）まで 403 になり、利用側（mulukhiya-toot-proxy の
      # `/piefed/communities`）では PieFed の障害が「権限が無い」に見え、Sentry にも届かなかった。
      # ⚠ 包むのは、PieFed が要求を 4xx で拒んだとき（資格情報の誤り）だけ。振り分けは `login_error`。
      def login
        return if @jwt
        @login_mutex.synchronize do
          return if @jwt
          # ⚠ `cause: nil`。覚えた例外を呼び出し側の `rescue` の中で上げ直すと、無関係な例外が
          # `cause` に付いて残る（0.8.0 のリリース前レビュー）。
          raise @login_error, cause: nil if @login_error
          attempt_login
        end
      rescue => e
        raise login_error(e)
      end

      def clip(body)
        login unless @jwt
        body ||= {}
        body.deep_symbolize_keys!
        raise Ginseng::RequestError, 'invalid community' unless @params[:community]
        # ⚠ トゥートの URI は 1 回だけ解決し、公開範囲の判定と本文の補完で使い回す。
        # `TootURI#toot` のメモ化はオブジェクト単位なので、解決し直すと `fetch_status`
        # がもう 1 回走り、**判定した投稿と転載する本文が別の取得から来る**。
        uri = status_uri(body[:url])
        return nil unless clippable?(uri)
        data = {community_id: @params[:community], title: clip_title(body[:name], uri)}
        enrich_data(data, uri)
        return http.post("/api/#{api_version}/post", {
          body: data,
          headers: {'Authorization' => "Bearer #{@jwt}"},
        })
      end

      def communities
        login unless @jwt
        communities = []
        uri = self.uri.clone
        uri.path = "/api/#{api_version}/community/list"
        @config['/piefed/community/types'].each do |type_|
          page = 1
          loop do
            uri.query_values = {type_:, page:}
            response = http.get(uri, {headers: {'Authorization' => "Bearer #{@jwt}"}})
            communities.concat(response['communities'])
            break unless response['next_page']
            page += 1
          end
        end
        return communities.to_h {|v| [v.dig('community', 'id').to_i, v.dig('community', 'title')]}
      end

      # 🔴 **`inspect` と JSON に資格情報を出さない (#35)。** 既定の `#inspect` も ActiveSupport の
      # `as_json` も ivar を並べるので、`p service` も `logger.info(service:)` も `password` と
      # `@jwt` を平文で出していた（`password` が暗号化された値なら暗号文）。
      # ⚠ `to_json` は ActiveSupport が `as_json` から作る。
      # ⚠ 塞いだのはこの 2 系統だけ。`instance_values` / `to_yaml` は ivar をそのまま出す。
      def inspect
        return "#<#{self.class} host=#{uri.host.inspect} user=#{username.inspect}>"
      end

      def as_json(*)
        return {'host' => uri.host, 'user' => username}
      end

      private

      # `login` の失敗を、利用側が状態コードで見分けられる形にする (#40)。
      #
      # - PieFed が `CREDENTIAL_STATUSES` の状態で拒んだ（資格情報の誤り）→ `AuthError`（403）。
      #   `source_class` に元のクラスが残る。⚠ 上流の状態コードは message（`Bad response 401`）にだけ残る
      # - それ以外の `GatewayError`（5xx・3xx・404・408 / 425 / 429・タイムアウト・JWT の無い応答）→ そのまま（502）
      # - `ConfigError`（`api_version` の形）など、ほかの `Ginseng::Error` もそのまま
      # - ⚠⚠ **こちらの不具合（`NoMethodError` など）も包まない。** 403 に化けると、誰も気づかない
      #
      # 🔴 **4xx を丸ごと包まない（0.8.0 のリリース前レビュー）。** 404（口が無い・`api_version` の誤り）や
      # 425（core が再送する一時的な失敗）まで 403 になり、利用側では「権限が無い」として Sentry に届かなかった。
      # 🔴 **応答を持つものだけ見る。** `source_status` は応答が無いと message の末尾の 3 桁を読むので、
      # `... port 443` のような文言の失敗が 4xx に見えうる。
      def login_error(error)
        return error unless error.is_a?(Ginseng::GatewayError) && error.response
        return error unless CREDENTIAL_STATUSES.include?(error.source_status)
        return Ginseng::AuthError.create(error)
      end

      # ⚠ ロックの中で呼ぶ。⚠ `Thread#kill` や `Timeout` で中断された試行は `rescue` を通らないので
      # 失敗として覚えない（次の呼び出しはログインし直す）。
      def attempt_login
        response = http.post("/api/#{api_version}/user/login", {
          body: {username:, password:},
        })
        @jwt = extract_jwt(response)
      rescue => e
        @login_error = e
        raise
      end

      # 🔴 **JWT が取れなければ失敗にする (#30 の 2 項目め)。** `@jwt = nil` のまま例外なしで
      # 戻ると、続く `clip` が空の Bearer で投稿に進む。
      # ⚠ 例外は `GatewayError`（502）。200 で JWT が無いのは資格情報の誤りではなく、相手の応答が
      # 壊れている (#40)。0.7.0 までは `AuthError`（403）だった。
      # ⚠⚠ `response['jwt']` と書かない。`HTTParty::Response#[]` は中身へ委譲するので、
      # JSON でない応答では `String#[]` になり、**本文に `jwt` の字があればそれを JWT と読む**
      # （実測: `<html>login with jwt</html>` で `"jwt"`）。
      # ⚠ JWT の字（base64url と `.`）だけを受ける。改行入りの値は `clip` の Authorization で
      # Net::HTTP に拒まれ、**その例外の文言に値がそのまま載っていた**（ログのマスクも外れる）。
      # 🔴 **壊れた JSON の本文を例外に載せない。** `parsed_response` は読んだ時点で解析し、
      # `JSON::ParserError` のメッセージは入力をそのまま含む（実測: `{"jwt": "…", broken` で
      # JWT ごと載った）。⚠⚠ **`cause` にも載せない。** `rescue` の中で上げると `JSON::ParserError` が
      # `cause` に付き、Sentry は `cause` の message まで送る（0.8.0 のリリース前レビュー）。
      def extract_jwt(response)
        data = response.respond_to?(:parsed_response) ? response.parsed_response : response
        jwt = data['jwt'] if data.is_a?(Hash)
        return jwt if jwt.is_a?(String) && jwt.match?(JWT_PATTERN)
        raise Ginseng::GatewayError, 'login: no jwt in the response', cause: nil
      rescue JSON::ParserError
        raise Ginseng::GatewayError, 'login: unreadable response', cause: nil
      end

      # クリップしてよいか。
      #
      # ⚠ URL が無い・読めなければ true。**投稿を取得しないので転載にはならず**、
      # 投稿されるのは呼び出し側が渡した `name` だけ。
      #
      # ⚠⚠ **公開でないトゥートは例外にせず false を返す。**`public?` は「外へ出して
      # よい公開範囲か」（`ginseng-fediverse` の判定）。弾くのは「非公開の投稿を外部へ転載しない」という
      # **利用者の操作として正常な結果**。🔴 例外にすると利用側の Sentry に上がり、
      # Sidekiq の再試行で 1 操作が 4 件に膨らんでいた（mulukhiya-toot-proxy#4750 /
      # Sentry `MULUKHIYA-TOOT-PROXY-17`）。
      # ⚠ 弾いたことは warn で残す（黙って消すと、クリップされない理由が誰にも分からない）。
      #
      # ⚠ **公開だと確認できない投稿も、同じく false (#30)。** Mastodon の private / direct は匿名の
      # 取得が 404 になる（消えた投稿・無い投稿と見分けられない）。→ `unconfirmed?`
      # 🔴 **連合なし（Misskey の `localOnly` / glitch-soc の `local_only`）を弾くかは、
      # 利用側が刺している `ginseng-fediverse` の版で決まる (#20)。** 弾くのは 4.0.0 以降と
      # 2.0.5 以降の 2.0.x で、**3.0.0〜3.1.4 と 2.0.4 以前では公開として通る**。
      # ⚠ この gem は fediverse の床を宣言していない（宣言すると 2.0.x 系の利用側を締め出す）。
      # ⚠⚠ **`TootURI` / `NoteURI` のオブジェクトを渡した利用側では、判定も取得も
      # 渡したクラスの実装で行う (#27)。** 上の「`ginseng-fediverse` の判定」「匿名の取得」は
      # gem の既定のクラスの話。🔴 **取得先ホストの検証（`host_validator`）も渡した側で決まる**
      # — 無条件に nil を返すサブクラスを渡すと、`clip` の SSRF 検証が外れる。
      def clippable?(uri)
        return true unless uri
        return true if uri.public?
        warn_skipped('not public', uri)
        return false
      rescue Ginseng::GatewayError => e
        raise unless unconfirmed?(e)
        warn_skipped('not found or not public', uri)
        return false
      end

      def warn_skipped(message, uri)
        @logger.warn(clipper: self.class.to_s, method: :clip, message:, url: uri.to_s)
      end

      # 投稿の取得の失敗が「匿名には見せられない・無い」という答えか (#30)。
      #
      # ⚠ **許す側を並べる。** 5xx・429・タイムアウトなど、やり直せば通りうる失敗と、`HIDDEN_NOTE_CODES`
      # でない 400（こちらの要求の誤り）は、例外のまま上げて利用側に再試行・通知させる。
      # ⚠ 404 は、相手の実装も本文も問わない（URL の誤りや、API の口が無いサーバーも入る）。
      # ⚠ 応答を持つものだけ見る（`login_error` と同じ理由）。
      def unconfirmed?(error)
        return false unless error.response
        return true if error.source_status == 404
        return false unless error.source_status == 400
        body = error.source_body
        detail = body['error'] if body.is_a?(Hash)
        return detail.is_a?(Hash) && HIDDEN_NOTE_CODES.include?(detail['code'])
      end

      def enrich_data(data, uri)
        return unless uri
        data[:url] = uri.to_s
        data[:body] ||= "via: #{uri}"
      end

      # 投稿のタイトル。`name` → 投稿の要約 → 投稿の URL の順に、空でない最初のものを使う (#31)。
      #
      # 🔴 **空のタイトルで投稿しに行かない。** 本文の無い Misskey ノート（画像だけ・純粋なリノート）は
      # 要約が `''` になり（ginseng-fediverse 6.0.2 から）、空のタイトルで `/post` へ POST していた。
      # 🔴 **何も無ければ `RequestError`。** `url` が無い・投稿として読めず、`name` も無いと、
      # 0.7.0 までは `nil.gsub` の `NoMethodError` だった。⚠ 投稿でない URL（Pleroma の
      # `/objects/…` など）を、投稿でないまま転載することはしない（`clippable?` の前提）。
      # ⚠ 要約は `name` が無いときだけ訊く（取得済みの投稿でも、訊かずに済むなら訊かない）。
      # ⚠ `name` は従来どおり切り詰めない。要約と URL は `/piefed/subject/max_length` で切り詰める。
      def clip_title(name, uri)
        title = normalize_title(name)
        return title unless title.empty?
        max_length = @config['/piefed/subject/max_length']
        [-> {uri&.subject}, -> {uri&.to_s}].each do |candidate|
          title = normalize_title(candidate.call)
          return title.ellipsize(max_length) unless title.empty?
        end
        raise Ginseng::RequestError, 'clip: no title (no name and no readable status URL)'
      end

      def normalize_title(value)
        return value.to_s.gsub(/[\r\n[:blank:]]/, ' ').strip
      end

      # トゥート（ノート）の URI。URL が無い・読めなければ nil。
      def status_uri(url)
        return nil unless url
        return create_status_uri(url)
      end

      # 🔴🔴 **渡されたものが既に `TootURI` / `NoteURI` なら、作り直さない (#27)。**
      # ⚠⚠ 利用側は自前のサブクラスを渡してくる（`Mulukhiya::TootURI` など）。文字列へ
      # 戻して gem のクラスで作り直すと、**サブクラスの上書きが黙って外れる** —
      # `ginseng-fediverse 5.0.0` の `host_validator`（自サーバー宛だけ検証を外す口）が
      # 届かず、自サーバーが内部アドレスに解決される構成では、自サーバーの投稿を
      # クリップできなくなる（利用側からは外す手段が無い）。
      # ⚠ `valid?` でないものは従来どおり作り直す（`TootURI` として渡されたノートの URL）。
      # 🔴 その場合はサブクラスの上書きも落ちる。**渡す側は `valid?` なものを渡すこと。**
      # ⚠ 判定は `is_a?` で絞る。`valid?` を持つだけのもの（素の `Ginseng::URI`）は
      # `public?` を持たないので、通すと `clippable?` で落ちる。
      #
      # 🔴 **userinfo（`https://u:p@host/…`）(#31) と、クエリ・フラグメント (#54) は外す。** URL は
      # 投稿の `url` と本文の `via:`（タイトルを URL で補うときはタイトルにも）に載って PieFed で公開される。
      # 投稿の ID はパスだけから取り出す（`TootURI#toot_id` / `NoteURI#note_id`）ので、落としても
      # 指す投稿は変わらない。⚠ 外すのは返す側の複製で、渡されたオブジェクトは変えない
      # ⚠ `dup` ではなく `clone`。クラスはどちらでも保たれるが、`dup`（Addressable は作り直す）は
      # ivar（取得済みの投稿のメモ）と特異メソッドの上書きを落とす。
      def create_status_uri(src)
        return public_uri(src) if status_uri?(src) && src.valid?
        dest = Ginseng::Fediverse::TootURI.parse(src.to_s)
        dest = Ginseng::Fediverse::NoteURI.parse(dest) unless dest&.valid?
        return public_uri(dest) if dest&.valid?
      end

      def public_uri(uri)
        return uri unless uri.userinfo || uri.query || uri.fragment
        uri = uri.clone(freeze: false)
        uri.userinfo = nil
        uri.query = nil
        uri.fragment = nil
        return uri
      end

      def status_uri?(src)
        return [Ginseng::Fediverse::TootURI, Ginseng::Fediverse::NoteURI].any? {|c| src.is_a?(c)}
      end
    end
  end
end
