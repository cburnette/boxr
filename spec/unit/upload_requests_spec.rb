# frozen_string_literal: true

require 'spec_helper'
require 'parallel'
require 'tempfile'

describe 'Upload requests' do
  let(:content) { 'abcdefghij' }
  let(:sessions_uri) { "#{Boxr::Client::UPLOAD_URI}/files/upload_sessions" }
  let(:session_uri) { "#{sessions_uri}/s1" }
  let(:client) { Boxr::Client.new('valid') }

  def json(status, body)
    { status: status, body: JSON.dump(body) }
  end

  def bearer(token, headers = {})
    { headers: { 'Authorization' => "Bearer #{token}", **headers } }
  end

  def sha1(string)
    "sha=#{Digest::SHA1.base64digest(string)}"
  end

  def with_file(bytes, mode = 'rb', &)
    Tempfile.create('upload') do |tmp|
      tmp.binmode
      tmp.write(bytes)
      tmp.flush
      File.open(tmp.path, mode, &)
    end
  end

  def accept_parts(token)
    stub_request(:put, session_uri).with(**bearer(token)).to_return do |request|
      json(200, part: { offset: request.headers['Content-Range'][/\d+/].to_i })
    end
  end

  def expect_complete_upload(io, n_threads:, token:)
    file = client.chunked_upload_file_from_io(io, '12345', 'test.txt', n_threads: n_threads)

    expect(file.id).to eq('67890')
    { '0-3' => 'abcd', '4-7' => 'efgh', '8-9' => 'ij' }.each do |range, part|
      headers = { 'Content-Range' => "bytes #{range}/10", 'Digest' => sha1(part) }
      expect(a_request(:put, session_uri).with(body: part, **bearer(token, headers)))
        .to have_been_made.once
    end
    parts = [{ offset: 0 }, { offset: 4 }, { offset: 8 }]
    expect(a_request(:post, "#{session_uri}/commit")
      .with(body: { parts: parts, attributes: {} }, **bearer(token, 'Digest' => sha1(content))))
      .to have_been_made.once
  end

  before do
    stub_request(:post, sessions_uri).to_return(json(201, id: 's1', part_size: 4))
    stub_request(:post, "#{session_uri}/commit")
      .to_return(json(201, entries: [{ id: '67890' }]))
  end

  [1, 3].each do |n_threads|
    context "with #{n_threads} chunked upload thread(s)" do
      it 'sends every part of an in-memory IO' do
        accept_parts('valid')
        expect_complete_upload(StringIO.new(content), n_threads: n_threads, token: 'valid')
      end

      it 'sends every part of a file' do
        accept_parts('valid')
        with_file(content) do |file|
          expect_complete_upload(file, n_threads: n_threads, token: 'valid')
        end
      end

      it 'leaves the IO at the start when a part fails' do
        stub_request(:put, session_uri).to_return(status: 429)
        stub_request(:delete, session_uri).to_return(status: 204)
        io = StringIO.new(content)

        expect { client.chunked_upload_file_from_io(io, '12345', 'test.txt', n_threads: n_threads) }
          .to raise_error(Boxr::BoxrError)
        expect(io.pos).to eq(0)
      end

      context 'when the token expires after the session opens' do
        let(:client) do
          Boxr::Client.new('expired', refresh_token: 'r0', client_id: nil, client_secret: nil)
        end
        let(:unauthorized) do
          { status: 401, headers: { 'WWW-Authenticate' => 'Bearer error="invalid_token"' } }
        end
        let!(:refresh) do
          stub_request(:post, Boxr::Client::AUTH_URI)
            .with(body: /refresh_token=r0&/)
            .to_return(json(200, access_token: 'new', refresh_token: 'r1'))
        end

        before do
          stub_request(:get, "#{Boxr::Client::USERS_URI}/me")
            .with(**bearer('expired')).to_return(unauthorized)
          accept_parts('new')
        end

        it 'refreshes once and resends the rejected parts' do
          stub_request(:put, session_uri).with(**bearer('expired')).to_return(unauthorized)
          expect_complete_upload(StringIO.new(content), n_threads: n_threads, token: 'new')
          expect(refresh).to have_been_requested.once
        end

        it 'refreshes once and resends the parts whose connection was closed' do
          stub_request(:put, session_uri).with(**bearer('expired'))
                                         .to_raise(HTTPClient::KeepAliveDisconnected)
          expect_complete_upload(StringIO.new(content), n_threads: n_threads, token: 'new')
          expect(refresh).to have_been_requested.once
        end
      end
    end
  end

  it 'uploads chunks on the requested number of threads' do
    accept_parts('valid')
    allow(Parallel).to receive(:map).and_call_original
    client.chunked_upload_file_from_io(StringIO.new(content), '12345', 'test.txt', n_threads: 3)
    expect(Parallel).to have_received(:map).with(anything, in_threads: 3)
  end

  context 'when the connection closes during a regular upload' do
    let(:client) do
      Boxr::Client.new('old', refresh_token: 'r0', client_id: nil, client_secret: nil)
    end
    let(:me_uri) { "#{Boxr::Client::USERS_URI}/me" }

    def upload
      client.upload_file_from_io(StringIO.new(content), '12345', name: 'test.txt',
                                                                 preflight_check: false)
    end

    before do
      stub_request(:post, Boxr::Client::FILES_UPLOAD_URI)
        .with(**bearer('old')).to_raise(HTTPClient::KeepAliveDisconnected)
    end

    it 'refreshes an expired token and resends the file' do
      body = nil
      stub_request(:get, me_uri).to_return(
        status: 401, headers: { 'WWW-Authenticate' => 'Bearer error="invalid_token"' }
      )
      stub_request(:post, Boxr::Client::AUTH_URI)
        .to_return(json(200, access_token: 'new', refresh_token: 'r1'))
      stub_request(:post, Boxr::Client::FILES_UPLOAD_URI)
        .with(**bearer('new')).to_return do |request|
          body = request.body
          json(201, entries: [{ id: '67890' }])
        end

      expect(upload.id).to eq('67890')
      expect(body).to include(content)
    end

    it 'raises the original error when the token is still valid' do
      stub_request(:get, me_uri).to_return(json(200, id: '1'))
      expect { upload }.to raise_error(HTTPClient::KeepAliveDisconnected)
    end
  end

  it 'sends the checksum of the whole file when the IO was not rewound' do
    stub_request(:post, Boxr::Client::FILES_UPLOAD_URI)
      .with(headers: { 'Content-MD5' => Digest::SHA1.hexdigest(content) })
      .to_return(json(201, entries: [{ id: '67890' }]))
    io = StringIO.new
    io << content

    file = client.upload_file_from_io(io, '12345', name: 'test.txt', preflight_check: false)
    expect(file.id).to eq('67890')
  end

  it 'sends the attributes, then the stored bytes and their checksum, when a file transcodes' do
    bytes = "caf\xE9\n".b
    body = nil
    stub_request(:post, Boxr::Client::FILES_UPLOAD_URI)
      .with(headers: { 'Content-MD5' => Digest::SHA1.hexdigest(bytes) })
      .to_return do |request|
        body = request.body.b
        json(201, entries: [{ id: '67890' }])
      end

    with_file(bytes, 'r:ISO-8859-1:UTF-8') do |file|
      client.upload_file_from_io(file, '12345', name: 'test.txt', preflight_check: false)
    end
    expect(body).to match(/name="attributes".*name="file".*\r\n\r\n#{bytes}\r\n--/mn)
  end
end
