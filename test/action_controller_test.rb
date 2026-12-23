require 'helper'

class ActionControllerTest < ActionDispatch::IntegrationTest
  class SessionWithSaveCounter < ActiveRecord::SessionStore::Session
    self.table_name = "sessions"

    class << self
      attr_accessor :save_calls
    end

    self.save_calls = 0

    def save(*)
      self.class.save_calls += 1
      super
    end
  end

  class SqlBypassWithFindCounter < ActiveRecord::SessionStore::SqlBypass
    self.table_name = "sessions"

    class << self
      attr_accessor :find_by_session_id_calls

      def find_by_session_id(session_id)
        self.find_by_session_id_calls += 1
        super
      end
    end

    self.find_by_session_id_calls = 0
  end

  class LookupRecorder < SimpleDelegator
    attr_reader :lookups

    def initialize(session_class)
      super
      @lookups = []
    end

    def find_by_session_id(session_id)
      lookups << session_id
      super
    end
  end

  module CompatibilityCollation
    def self.compare(a, b)
      normalize(a) <=> normalize(b)
    end

    def self.normalize(string)
      string.dup.force_encoding(Encoding::UTF_8).unicode_normalize(:nfkc)
    end
  end

  class TestController < ActionController::Base
    protect_from_forgery
    def no_session_access
      head :ok
    end

    def set_session_value
      raise "missing session!" unless session
      session[:foo] = params[:foo] || "bar"
      head :ok
    end

    def get_session_value
      render :plain => "foo: #{session[:foo].inspect}"
    end

    def set_nested_session_value
      session[:foo] = { "bar" => "baz", "qux" => "quux" }
      head :ok
    end

    def change_nested_session_value_in_place
      session[:foo]["bar"] = params[:bar]
      head :ok
    end

    def delete_nested_session_key_in_place
      session[:foo].delete("qux")
      head :ok
    end

    def get_session_id
      render :plain => "#{request.session['session_id']}"
    end

    def call_reset_session
      session[:foo]
      reset_session
      reset_session if params[:twice]
      session[:foo] = "baz"
      head :ok
    end

    def renew
      request.env["rack.session.options"][:renew] = true
      head :ok
    end

    def log_in
      session[:user_id] = "logged_in_user"
      head :ok
    end

    def get_user_id
      render :plain => "user_id: #{session[:user_id].inspect}"
    end

    # Simulates a slow request (e.g. a page load or API call) that is still in
    # flight when a concurrent logout request calls reset_session, destroying
    # the session record. This request has already loaded the session,
    # including user_id, before the logout happens. If the store then wrote
    # this request's stale copy of the session back to the database, the
    # user would be logged back in, undoing the logout.
    def in_flight_request_during_logout
      session[:user_id] # load the session before the concurrent logout
      ActiveRecord::SessionStore::Session.delete_all # the concurrent logout
      session[:last_page] = params[:last_page] if params[:last_page]
      head :ok
    end
  end

  def setup
    ActionDispatch::Session::ActiveRecordStore.session_class.drop_table! rescue nil
    ActionDispatch::Session::ActiveRecordStore.session_class.create_table!
  end

  %w{ session sql_bypass }.each do |class_name|
    define_method("test_in_place_change_to_nested_session_value_is_persisted_with_#{class_name}_store") do
      with_store class_name do
        with_test_route_set do
          get '/set_nested_session_value'
          assert_response :success

          get '/change_nested_session_value_in_place', params: { bar: "changed" }
          assert_response :success

          get '/get_session_value'
          assert_response :success
          assert_equal "foo: #{{ "bar" => "changed", "qux" => "quux" }.inspect}", response.body
        end
      end
    end

    define_method("test_in_place_deletion_of_nested_session_key_is_persisted_with_#{class_name}_store") do
      with_store class_name do
        with_test_route_set do
          get '/set_nested_session_value'
          assert_response :success

          get '/delete_nested_session_key_in_place'
          assert_response :success

          get '/get_session_value'
          assert_response :success
          assert_equal "foo: #{{ "bar" => "baz" }.inspect}", response.body
        end
      end
    end

    define_method("test_setting_and_getting_session_value_with_#{class_name}_store") do
      with_store class_name do
        with_test_route_set do
          get '/set_session_value'
          assert_response :success
          assert cookies['_session_id']

          get '/get_session_value'
          assert_response :success
          assert_equal 'foo: "bar"', response.body

          get '/set_session_value', :params => { :foo => "baz" }
          assert_response :success
          assert cookies['_session_id']

          get '/get_session_value'
          assert_response :success
          assert_equal 'foo: "baz"', response.body

          get '/call_reset_session'
          assert_response :success
          assert_not_equal [], headers['Set-Cookie']
        end
      end
    end

    # Guards against a vulnerability in versions before 2.3.0 that undid
    # logouts. See in_flight_request_during_logout above.
    define_method("test_logout_during_in_flight_request_does_not_restore_user_id_with_#{class_name}_store") do
      with_store class_name do
        with_test_route_set do
          get '/log_in'
          assert_response :success
          logged_in_session_id = cookies['_session_id']
          assert logged_in_session_id

          get '/get_user_id'
          assert_response :success
          assert_equal 'user_id: "logged_in_user"', response.body

          get '/in_flight_request_during_logout'
          assert_response :success
          assert_equal 0, ActiveRecord::SessionStore::Session.count, "should not recreate the logged-out session"
          assert_equal logged_in_session_id, cookies['_session_id'], "should not issue a new session id for the logged-out session"

          get '/get_user_id'
          assert_response :success
          assert_equal 'user_id: nil', response.body, "should not restore user_id after logout"
        end
      end
    end

    # As above, but the in-flight request also modifies the session, so the
    # store has changes it wants to save when the request finishes.
    define_method("test_logout_during_in_flight_request_that_modifies_session_does_not_restore_user_id_with_#{class_name}_store") do
      with_store class_name do
        with_test_route_set do
          get '/log_in'
          assert_response :success
          logged_in_session_id = cookies['_session_id']
          assert logged_in_session_id

          get '/get_user_id'
          assert_response :success
          assert_equal 'user_id: "logged_in_user"', response.body

          get '/in_flight_request_during_logout', :params => { :last_page => "/dashboard" }
          assert_response :success
          assert_equal 0, ActiveRecord::SessionStore::Session.count, "should not recreate the logged-out session"
          assert_equal logged_in_session_id, cookies['_session_id'], "should not issue a new session id for the logged-out session"

          get '/get_user_id'
          assert_response :success
          assert_equal 'user_id: nil', response.body, "should not restore user_id after logout"
        end
      end
    end

    define_method("test_renewing_with_#{class_name}_store") do
      with_store class_name do
        with_test_route_set do
          get '/set_session_value'
          assert_response :success
          assert cookies['_session_id']

          get '/renew'
          assert_response :success
          assert_not_equal [], headers['Set-Cookie']
        end
      end
    end
  end

  def test_getting_nil_session_value
    with_test_route_set do
      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: nil', response.body
    end
  end

  def test_default_same_site_derives_SameSite_from_env
    with_test_route_set do
      get "/set_session_value"
      assert_match %r{SameSite=Lax}i, headers["Set-Cookie"]
    end
  end

  def test_explicit_same_site_sets_SameSite
    session_options(same_site: :strict)

    with_test_route_set do
      get "/set_session_value"
      assert_match %r{SameSite=Strict}i, headers["Set-Cookie"]
    end
  end

  def test_explicit_nil_same_site_omits_SameSite
    session_options(same_site: nil)

    with_test_route_set do
      get "/set_session_value"
      assert_no_match %r{SameSite=}i, headers["Set-Cookie"]
    end
  end

  def test_calling_reset_session_twice_does_not_raise_errors
    with_test_route_set do
      get '/call_reset_session', :params => { :twice => "true" }
      assert_response :success

      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: "baz"', response.body
    end
  end

  def test_setting_session_value_after_session_reset
    with_test_route_set do
      get '/set_session_value'
      assert_response :success
      assert cookies['_session_id']
      session_id = cookies['_session_id']

      get '/call_reset_session'
      assert_response :success
      assert_not_equal [], headers['Set-Cookie']

      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: "baz"', response.body

      get '/get_session_id'
      assert_response :success
      assert_not_equal session_id, response.body
    end
  end

  def test_getting_session_value_after_session_reset
    with_test_route_set do
      get '/set_session_value'
      assert_response :success
      assert cookies['_session_id']
      session_cookie = cookies.get_cookie('_session_id')

      get '/call_reset_session'
      assert_response :success
      assert_not_equal [], headers['Set-Cookie']

      cookies << session_cookie # replace our new session_id with our old, pre-reset session_id

      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: nil', response.body, "data for this session should have been obliterated from the database"
    end
  end

  def test_getting_from_nonexistent_session
    with_test_route_set do
      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: nil', response.body
      assert_nil cookies['_session_id'], "should only create session on write, not read"
    end
  end

  def test_getting_session_id
    with_test_route_set do
      get '/set_session_value'
      assert_response :success
      assert cookies['_session_id']
      session_id = cookies['_session_id']

      get '/get_session_id'
      assert_response :success
      assert_equal session_id, response.body, "should be able to read session id without accessing the session hash"
    end
  end

  def test_doesnt_write_session_cookie_if_session_id_is_already_exists
    with_test_route_set do
      get '/set_session_value'
      assert_response :success
      assert cookies['_session_id']

      get '/get_session_value'
      assert_response :success
      assert_nil headers['Set-Cookie'], "should not resend the cookie again if session_id cookie is already exists"
    end
  end

  def test_doesnt_persist_unchanged_session
    with_session_class SessionWithSaveCounter do
      with_test_route_set do
        public_session_id = 'public-session-id'
        private_session_id = Rack::Session::SessionId.new(public_session_id).private_id
        SessionWithSaveCounter.create!(:session_id => private_session_id, :data => { 'foo' => 'bar' })
        cookies['_session_id'] = public_session_id

        SessionWithSaveCounter.save_calls = 0

        get '/get_session_value'
        assert_response :success
        assert_equal 'foo: "bar"', response.body

        assert_equal 0, SessionWithSaveCounter.save_calls
      end
    end
  end

  def test_reuses_loaded_session_record_from_env_when_writing_session
    with_session_class SqlBypassWithFindCounter do
      with_test_route_set do
        get '/set_session_value'
        assert_response :success
        assert cookies['_session_id']

        SqlBypassWithFindCounter.find_by_session_id_calls = 0

        get '/set_session_value', :params => { :foo => "baz" }
        assert_response :success

        assert_equal 1, SqlBypassWithFindCounter.find_by_session_id_calls
      end
    end
  end

  def test_prevents_session_fixation
    with_test_route_set do
      get '/set_session_value'
      assert_response :success
      assert cookies['_session_id']

      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: "bar"', response.body
      session_id = cookies['_session_id']
      assert session_id

      reset!

      get '/get_session_value', :params => { :_session_id => session_id }
      assert_response :success
      assert_equal 'foo: nil', response.body
      assert_not_equal session_id, cookies['_session_id']
    end
  end

  def test_allows_session_fixation
    session_options(cookie_only: false)

    with_test_route_set do
      get '/set_session_value'
      assert_response :success
      assert cookies['_session_id']

      get '/get_session_value'
      assert_response :success
      assert_equal 'foo: "bar"', response.body
      session_id = cookies['_session_id']
      assert session_id

      reset!

      get '/set_session_value', :params => { :_session_id => session_id, :foo => "baz" }
      assert_response :success
      assert_equal session_id, cookies['_session_id']

      get '/get_session_value', :params => { :_session_id => session_id }
      assert_response :success
      assert_equal 'foo: "baz"', response.body
      assert_equal session_id, cookies['_session_id']
    end
  end

  def test_incoming_invalid_session_id_via_cookie_should_be_ignored
    with_test_route_set do
      open_session do |sess|
        sess.cookies['_session_id'] = 'INVALID'

        sess.get '/set_session_value'
        new_session_id = sess.cookies['_session_id']
        assert_not_equal 'INVALID', new_session_id

        sess.get '/get_session_value'
        new_session_id_2 = sess.cookies['_session_id']
        assert_equal new_session_id, new_session_id_2
      end
    end
  end

  def test_incorrectly_encoded_session_id_via_cookie_should_be_ignored
    with_test_route_set do
      open_session do |sess|
        incorrectly_encoded_id = "\xAA\xAA".dup.force_encoding('UTF-8')
        sess.cookies['_session_id'] = incorrectly_encoded_id
        sess.get '/set_session_value'
        new_session_id = sess.cookies['_session_id']
        assert_not_equal incorrectly_encoded_id, new_session_id

        sess.get '/get_session_value'
        new_session_id_2 = sess.cookies['_session_id']
        assert_equal new_session_id, new_session_id_2
      end
    end
  end

  def test_incoming_invalid_session_id_via_parameter_should_be_ignored
    session_options(cookie_only: false)

    with_test_route_set do
      open_session do |sess|
        sess.get '/set_session_value', :params => { :_session_id => 'INVALID' }
        new_session_id = sess.cookies['_session_id']
        assert_not_equal 'INVALID', new_session_id

        sess.get '/get_session_value'
        new_session_id_2 = sess.cookies['_session_id']
        assert_equal new_session_id, new_session_id_2
      end
    end
  end

  def test_session_store_with_all_domains
    session_options(domain: :all)

    with_test_route_set do
      get '/set_session_value'
      assert_response :success
    end
  end

  %w{ session sql_bypass }.each do |class_name|
    define_method :"test_sessions_are_indexed_by_a_hashed_session_id_for_#{class_name}" do
      with_store(class_name) do
        with_test_route_set do
          get '/set_session_value'
          assert_response :success
          public_session_id = cookies['_session_id']

          session = ActiveRecord::SessionStore::Session.last
          assert session
          assert_not_equal public_session_id, session.session_id

          expected_private_id = Rack::Session::SessionId.new(public_session_id).private_id

          assert_equal expected_private_id, session.session_id
        end
      end
    end

    define_method :"test_unsecured_sessions_are_retrieved_and_migrated_for_#{class_name}" do
      with_store(class_name) do
        with_test_route_set do
          get '/set_session_value', params: { foo: 'baz' }
          assert_response :success
          public_session_id = cookies['_session_id']

          session = ActiveRecord::SessionStore::Session.last
          session.data # otherwise we cannot save
          session.session_id = public_session_id
          session.save!

          get '/get_session_value'
          assert_response :success
          assert_equal 'foo: "baz"', response.body

          session = ActiveRecord::SessionStore::Session.last
          assert_not_equal public_session_id, session.read_attribute(:session_id)
        end
      end
    end

    define_method :"test_unsecured_sessions_are_ignored_when_insecure_fallback_is_disabled_#{class_name}" do
      with_store(class_name) do
        session_options(secure_session_only: true)
        with_test_route_set do
          get '/set_session_value', params: { foo: 'baz' }
          assert_response :success
          public_session_id = cookies['_session_id']

          session = ActiveRecord::SessionStore::Session.last
          session.data # otherwise we cannot save
          session.session_id = public_session_id
          session.save!

          get '/get_session_value'
          assert_response :success

          session.reload
          new_session = ActiveRecord::SessionStore::Session.last
          assert_not_equal public_session_id, new_session.session_id
          assert_not_equal session.session_id, new_session.session_id
        end
      end
    end

    # to avoid a different kind of timing attack
    define_method :"test_sessions_cannot_be_retrieved_by_their_private_session_id_for_#{class_name}" do
      with_store(class_name) do
        with_test_route_set do
          get '/set_session_value', params: { foo: 'baz' }
          assert_response :success

          session = ActiveRecord::SessionStore::Session.last
          private_session_id = session.read_attribute(:session_id)

          cookies.merge("_session_id=#{private_session_id};path=/")

          get '/get_session_value'
          assert_response :success
          assert_equal 'foo: nil', response.body
        end
      end
    end

    define_method :"test_sessions_cannot_be_retrieved_by_an_equivalent_of_their_private_session_id_for_#{class_name}" do
      with_store(class_name) do
        with_compatibility_collation do
          with_test_route_set do
            get '/set_session_value', params: { foo: 'baz' }
            assert_response :success

            private_session_id = ActiveRecord::SessionStore::Session.last.read_attribute(:session_id)
            cookies['_session_id'] = private_session_id.sub('2', "\uFF12")

            get '/get_session_value'
            assert_response :success
            assert_equal 'foo: nil', response.body
          end
        end
      end
    end

    define_method :"test_only_well_formed_session_ids_are_looked_up_as_unsecured_sessions_for_#{class_name}" do
      recorder = LookupRecorder.new("ActiveRecord::SessionStore::#{class_name.camelize}".constantize)
      hash = 'a' * 64

      with_session_class(recorder) do
        with_test_route_set do
          ["\uFF12::#{hash}", "session-#{hash}", 'a' * 31, 'a' * 33, 'A' * 32, "#{'a' * 32}\n"].each do |session_id|
            recorder.lookups.clear
            cookies['_session_id'] = session_id

            get '/get_session_value'
            assert_response :success
            assert_includes recorder.lookups, Rack::Session::SessionId.new(session_id).private_id
            assert_not_includes recorder.lookups, session_id
          end

          recorder.lookups.clear
          cookies['_session_id'] = 'a' * 32

          get '/get_session_value'
          assert_response :success
          assert_includes recorder.lookups, 'a' * 32
        end
      end
    end
  end

  private
    def with_compatibility_collation
      connection = ActiveRecord::Base.connection
      connection.raw_connection.collation('compatibility', CompatibilityCollation)
      connection.change_column :sessions, :session_id, :string, collation: 'compatibility'
      yield
    end
end
