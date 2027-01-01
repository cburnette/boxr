# frozen_string_literal: true

module Boxr
  class Client # rubocop:disable Metrics/ClassLength
    attr_reader :access_token, :refresh_token, :client_id, :client_secret, :identifier, :as_user_id

    API_URI = 'https://api.box.com/2.0'
    AUTH_URI = 'https://api.box.com/oauth2/token'
    REVOKE_AUTH_URI = 'https://api.box.com/oauth2/revoke'
    UPLOAD_URI = 'https://upload.box.com/api/2.0'

    # rubocop:disable Style/MutableConstant
    ARCHIVES_URI = "#{API_URI}/archives"
    COLLABORATIONS_URI = "#{API_URI}/collaborations"
    COLLECTIONS_URI = "#{API_URI}/collections"
    COMMENTS_URI = "#{API_URI}/comments"
    EVENTS_URI = "#{API_URI}/events"
    FILE_METADATA_URI = "#{API_URI}/files"
    FILES_UPLOAD_URI = "#{UPLOAD_URI}/files/content"
    FILES_URI = "#{API_URI}/files"
    FOLDER_METADATA_URI = "#{API_URI}/folders"
    FOLDERS_URI = "#{API_URI}/folders"
    GROUP_MEMBERSHIPS_URI = "#{API_URI}/group_memberships"
    GROUPS_URI = "#{API_URI}/groups"
    METADATA_TEMPLATES_URI = "#{API_URI}/metadata_templates"
    SEARCH_URI = "#{API_URI}/search"
    SHARED_ITEMS_URI = "#{API_URI}/shared_items"
    TASK_ASSIGNMENTS_URI = "#{API_URI}/task_assignments"
    TASKS_URI = "#{API_URI}/tasks"
    USERS_URI = "#{API_URI}/users"
    WEB_LINKS_URI = "#{API_URI}/web_links"
    WEBHOOKS_URI = "#{API_URI}/webhooks"
    ZIP_DOWNLOADS_URI = "#{API_URI}/zip_downloads"
    # rubocop:enable Style/MutableConstant

    BOX_VERSION_HEADER_2025 = { 'box-version' => '2025.0' }.freeze

    DEFAULT_LIMIT = 100
    FOLDER_ITEMS_LIMIT = 1000

    FOLDER_AND_FILE_FIELDS = %i[type id sequence_id etag name created_at modified_at description
                                size path_collection created_by modified_by trashed_at purged_at
                                content_created_at content_modified_at owned_by shared_link folder_upload_email
                                parent item_status item_collection sync_state has_collaborations permissions tags
                                sha1 shared_link version_number comment_count lock extension is_package can_non_owners_invite].freeze
    FOLDER_AND_FILE_FIELDS_QUERY = FOLDER_AND_FILE_FIELDS.join(',')

    COMMENT_FIELDS = %i[type id is_reply_comment message tagged_message created_by created_at
                        item modified_at].freeze
    COMMENT_FIELDS_QUERY = COMMENT_FIELDS.join(',')

    TASK_FIELDS = %i[type id item due_at action message task_assignment_collection
                     is_completed created_by created_at].freeze
    TASK_FIELDS_QUERY = TASK_FIELDS.join(',')

    COLLABORATION_FIELDS = %i[type id created_by created_at modified_at expires_at status
                              accessible_by role acknowledged_at item].freeze
    COLLABORATION_FIELDS_QUERY = COLLABORATION_FIELDS.join(',')

    USER_FIELDS = %i[type id name login created_at modified_at role language timezone space_amount space_used
                     max_upload_size tracking_codes can_see_managed_users is_sync_enabled is_external_collab_restricted
                     status job_title phone address avatar_uri is_exempt_from_device_limits is_exempt_from_login_verification
                     enterprise my_tags].freeze
    USER_FIELDS_QUERY = USER_FIELDS.join(',')

    GROUP_FIELDS = %i[type id name created_at modified_at].freeze
    GROUP_FIELDS_QUERY = GROUP_FIELDS.join(',')

    WEB_LINK_FIELDS = %i[type id created_at created_by description etag item_status modified_at modified_by
                         name owned_by parent path_collection purged_at sequence_id shared_link trashed_at url].freeze
    WEB_LINK_FIELDS_QUERY = WEB_LINK_FIELDS.join(',')

    VALID_COLLABORATION_ROLES = ['editor', 'viewer', 'previewer', 'uploader', 'previewer uploader',
                                 'viewer uploader', 'co-owner', 'owner'].freeze

    TOKEN_REFRESH_LOCKS = ObjectSpace::WeakMap.new
    TOKEN_REFRESH_LOCKS_GUARD = Mutex.new
    private_constant :TOKEN_REFRESH_LOCKS, :TOKEN_REFRESH_LOCKS_GUARD

    def initialize(access_token = ENV['BOX_DEVELOPER_TOKEN'],
                   refresh_token: nil,
                   client_id: ENV['BOX_CLIENT_ID'],
                   client_secret: ENV['BOX_CLIENT_SECRET'],
                   enterprise_id: ENV['BOX_ENTERPRISE_ID'],
                   jwt_private_key: ENV['JWT_PRIVATE_KEY'],
                   jwt_private_key_password: ENV['JWT_PRIVATE_KEY_PASSWORD'],
                   jwt_public_key_id: ENV['JWT_PUBLIC_KEY_ID'],
                   identifier: nil,
                   as_user: nil,
                   proxy: nil,
                   &token_refresh_listener)
      @access_token = access_token
      raise BoxrError.new(boxr_message: 'Access token cannot be nil') if @access_token.nil?

      @refresh_token = refresh_token
      @client_id = client_id
      @client_secret = client_secret
      @enterprise_id = enterprise_id
      @jwt_private_key = jwt_private_key
      @jwt_private_key_password = jwt_private_key_password
      @jwt_public_key_id = jwt_public_key_id
      @identifier = identifier
      @as_user_id = ensure_id(as_user.is_a?(String) ? as_user.strip : as_user)
      @token_refresh_listener = token_refresh_listener
      BOX_CLIENT.proxy = proxy unless proxy.nil?
    end

    private

    def get(uri, query: nil, success_codes: [200], process_response: true, if_match: nil,
            box_api_header: nil, follow_redirect: true, extra_headers: nil)
      uri = Addressable::URI.encode(uri)

      res = with_auto_token_refresh do
        headers = standard_headers
        headers['If-Match'] = if_match unless if_match.nil?
        headers['BoxApi'] = box_api_header unless box_api_header.nil?
        headers.merge!(extra_headers) unless extra_headers.nil?

        BOX_CLIENT.get(uri, query: query, header: validated_headers(headers),
                            follow_redirect: follow_redirect)
      end

      check_response_status(res, success_codes)

      if process_response
        processed_response(res)
      else
        [res.body, res]
      end
    end

    def get_all_with_pagination(uri, query: {}, offset: 0, limit: DEFAULT_LIMIT,
                                follow_redirect: true)
      uri = Addressable::URI.encode(uri)
      entries = []

      loop do
        query[:limit] = limit
        query[:offset] = offset
        res = with_auto_token_refresh do
          headers = standard_headers
          BOX_CLIENT.get(uri, query: query, header: validated_headers(headers),
                              follow_redirect: follow_redirect)
        end

        unless res.status == 200
          raise BoxrError.new(status: res.status, body: res.body, header: res.header)
        end

        body_json = parse_response_body(res.body)
        if body_json.nil?
          raise BoxrError.new(status: res.status, body: res.body, header: res.header,
                              boxr_message: 'Blank response body from paginated endpoint')
        end

        total_count = body_json['total_count']
        offset += limit

        entries << body_json['entries']

        break if offset - total_count >= 0
      end

      BoxrCollection.new(entries.flatten.map { |i| BoxrMash.new(i) })
    end

    def post(uri, body, query: nil, success_codes: [201], process_body: true, digest: nil,
             content_md5: nil, content_type: nil, if_match: nil, if_non_match: nil, extra_headers: nil,
             before_retry: nil)
      uri = Addressable::URI.encode(uri)
      body = JSON.dump(body) if process_body

      res = with_auto_token_refresh(before_retry: before_retry) do
        headers = standard_headers
        headers['If-Match'] = if_match unless if_match.nil?
        headers['If-Non-Match'] = if_non_match unless if_non_match.nil?
        headers['Content-MD5'] = content_md5 unless content_md5.nil?
        headers['Content-Type'] = content_type unless content_type.nil?
        headers['Digest'] = digest unless digest.nil?
        headers.merge!(extra_headers) unless extra_headers.nil?

        BOX_CLIENT.post(uri, body: body, query: query, header: validated_headers(headers))
      end

      check_response_status(res, success_codes)

      processed_response(res)
    end

    def put(uri, body, query: nil, success_codes: [200, 201], process_body: true,
            content_type: nil, content_range: nil, digest: nil, if_match: nil, extra_headers: nil)
      uri = Addressable::URI.encode(uri)
      body = JSON.dump(body) if process_body

      res = with_auto_token_refresh do
        headers = standard_headers
        headers['If-Match'] = if_match unless if_match.nil?
        headers['Content-Type'] = content_type unless content_type.nil?
        headers['Content-Range'] = content_range unless content_range.nil?
        headers['Digest'] = digest unless digest.nil?
        headers.merge!(extra_headers) unless extra_headers.nil?

        BOX_CLIENT.put(uri, body: body, query: query, header: validated_headers(headers))
      end

      check_response_status(res, success_codes)

      processed_response(res)
    end

    def delete(uri, query: nil, success_codes: [204], if_match: nil, extra_headers: nil)
      uri = Addressable::URI.encode(uri)

      res = with_auto_token_refresh do
        headers = standard_headers
        headers['If-Match'] = if_match unless if_match.nil?
        headers.merge!(extra_headers) unless extra_headers.nil?

        BOX_CLIENT.delete(uri, query: query, header: validated_headers(headers))
      end

      check_response_status(res, success_codes)

      processed_response(res)
    end

    def options(uri, body, success_codes: [200])
      uri = Addressable::URI.encode(uri)

      res = with_auto_token_refresh do
        headers = standard_headers
        BOX_CLIENT.options(uri, body: JSON.dump(body), header: validated_headers(headers))
      end

      check_response_status(res, success_codes)

      processed_response(res)
    end

    def standard_headers
      headers = { 'Authorization' => "Bearer #{@access_token}" }
      headers['As-User'] = @as_user_id.to_s if @jwt_private_key.nil? && !@as_user_id.nil?
      headers
    end

    def validated_headers(headers)
      name, = headers.find do |_, value|
        Array(value).flatten.any? { |part| part.to_s.match?(/[\r\n\0]/) }
      end
      raise BoxrError.new(boxr_message: "Invalid characters in #{name} header") unless name.nil?

      headers
    end

    def with_auto_token_refresh(before_retry: nil)
      return yield unless @refresh_token || @jwt_private_key

      token = @access_token
      begin
        res = yield
      rescue HTTPClient::KeepAliveDisconnected
        # An expired token's 401 is lost if the connection closes mid-body, so ask again without one
        res = BOX_CLIENT.get("#{USERS_URI}/me", header: { 'Authorization' => "Bearer #{token}" })
        raise unless res.status == 401
      end
      if res.status == 401
        auth_header = res.header['WWW-Authenticate'][0]
        if auth_header&.include?('invalid_token')
          token_refresh_lock.synchronize { refresh_access_token if @access_token == token }

          before_retry&.call
          res = yield
        end
      end

      res
    end

    # A lock stored on the client would stop Marshal from dumping it
    def token_refresh_lock
      TOKEN_REFRESH_LOCKS_GUARD.synchronize { TOKEN_REFRESH_LOCKS[self] ||= Mutex.new }
    end

    def refresh_access_token
      if @refresh_token
        new_tokens = Boxr.refresh_tokens(@refresh_token, client_id: client_id,
                                                         client_secret: client_secret)
        @access_token = new_tokens.access_token
        @refresh_token = new_tokens.refresh_token
        @token_refresh_listener&.call(@access_token, @refresh_token,
                                      @identifier)
      else
        if @as_user_id
          new_token = Boxr.get_user_token(@as_user_id, private_key: @jwt_private_key,
                                                       private_key_password: @jwt_private_key_password, public_key_id: @jwt_public_key_id, client_id: @client_id, client_secret: @client_secret)
        else
          new_token = Boxr.get_enterprise_token(private_key: @jwt_private_key,
                                                private_key_password: @jwt_private_key_password, public_key_id: @jwt_public_key_id, enterprise_id: @enterprise_id, client_id: @client_id, client_secret: @client_secret)
        end
        @access_token = new_token.access_token
      end
    end

    def check_response_status(res, success_codes)
      return if success_codes.include?(res.status)

      raise BoxrError.new(status: res.status, body: res.body,
                          header: res.header)
    end

    def processed_response(res)
      body_json = parse_response_body(res.body)
      [BoxrMash.new(body_json), res]
    end

    # Parses a JSON response body. Returns nil for a blank body (the Box API
    # returns empty bodies for some responses), matching the prior leniency of
    # JSON.load while avoiding its unsafe object deserialization (create_additions).
    def parse_response_body(body)
      return nil if body.to_s.empty?

      JSON.parse(body)
    end

    def build_fields_query(fields, all_fields_query)
      if fields == :all
        { fields: all_fields_query }
      elsif fields.is_a?(Array) && fields.length.positive?
        { fields: fields.join(',') }
      else
        {}
      end
    end

    def to_comma_separated_string(values)
      return values if values.is_a?(String) || values.is_a?(Symbol)

      return unless values.is_a?(Array) && values.length.positive?

      values.join(',')
    end

    def build_range_string(from, to)
      range_string = "#{from},#{to}"
      range_string = nil if range_string == ','
      range_string
    end

    def ensure_id(item)
      if item.instance_of?(String) || item.instance_of?(Integer) || item.nil?
        return ensure_path_segment(item)
      end

      return ensure_path_segment(item.id) if item.respond_to?(:id)

      raise BoxrError.new(boxr_message: 'Expecting an id of class String or Integer, or object that responds to :id')
    end

    def ensure_path_segment(value)
      case value
      when nil, Integer
        return value
      when String, Symbol
        return value if value.match?(/\A[0-9A-Za-z_-]+\z/)
      end

      raise BoxrError.new(boxr_message: "Invalid ID or path segment: #{value.inspect}")
    end

    def restore_trashed_item(uri, name, parent)
      parent_id = ensure_id(parent)

      attributes = {}
      attributes[:name] = name unless name.nil?
      attributes[:parent] = { id: parent_id } unless parent_id.nil?

      restored_item, = post(uri, attributes)
      restored_item
    end

    def create_shared_link(uri, _item_id, access, unshared_at, can_download, can_preview, password)
      attributes = { shared_link: { access: access } }
      unless unshared_at.nil?
        attributes[:shared_link][:unshared_at] =
          unshared_at.to_datetime.rfc3339
      end
      attributes[:shared_link][:password] = password unless password.nil?
      attributes[:shared_link][:permissions] = {} unless can_download.nil? && can_preview.nil?
      attributes[:shared_link][:permissions][:can_download] = can_download unless can_download.nil?
      attributes[:shared_link][:permissions][:can_preview] = can_preview unless can_preview.nil?

      updated_item, = put(uri, attributes)
      updated_item
    end

    def disable_shared_link(uri)
      attributes = { shared_link: nil }

      updated_item, = put(uri, attributes)
      updated_item
    end
  end
end
