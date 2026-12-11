#!/usr/bin/env ruby
# frozen_string_literal: true

require 'webrick'
require 'json'
require 'net/http'
require 'uri'
require 'openssl'
require 'securerandom'
require 'fileutils'
require 'time'

APP_ROOT = File.expand_path(__dir__)
PUBLIC_DIR = File.join(APP_ROOT, 'public')
DATA_DIR = File.join(APP_ROOT, 'data')
STORE_PATH = File.join(DATA_DIR, 'store.json')

# Load .env if present (without overriding existing ENV vars)
env_file = File.join(APP_ROOT, '.env')
if File.exist?(env_file)
  File.readlines(env_file).each do |line|
    stripped = line.strip
    next if stripped.empty? || stripped.start_with?('#')

    key, value = stripped.split('=', 2)
    next unless key && value

    ENV[key.strip] ||= value.strip.gsub(/\A['"]|['"]\z/, '')
  end
end

PORT = (ENV['PORT'] || '8080').to_i
DEFAULT_GEMINI_MODEL = ENV['GEMINI_MODEL'] && !ENV['GEMINI_MODEL'].empty? ? ENV['GEMINI_MODEL'] : 'gemini-3.5-flash-lite'

def hash_password(password, salt)
  OpenSSL::PKCS5.pbkdf2_hmac(password, salt, 20_000, 32, 'sha256').unpack1('H*')
end

def secure_compare(a, b)
  return false unless a.bytesize == b.bytesize

  l = a.unpack('C*')
  r = b.unpack('C*')
  res = 0
  l.each_with_index { |byte, idx| res |= byte ^ r[idx] }
  res.zero?
end

class DataStore
  def initialize(path)
    @path = path
    @mutex = Mutex.new
    FileUtils.mkdir_p(File.dirname(@path))
    ensure_initialized
  end

  def transaction
    @mutex.synchronize do
      data = read_raw
      result = yield(data)
      write_raw(data)
      result
    end
  end

  def read
    @mutex.synchronize { read_raw }
  end

  private

  def ensure_initialized
    return if File.exist?(@path)

    initial_users = [
      build_user('asha', 'netra2026', 'Sunita Devi', 'ASHA Health Worker', 'Rampur PHC, Sitapur'),
      build_user('doctor', 'netra2026', 'Dr. Arjun Mehta', 'Ophthalmologist', 'District Eye Hospital, Lucknow')
    ]

    write_raw({
      'users' => initial_users,
      'sessions' => {},
      'reports' => []
    })
  end

  def build_user(username, password, full_name, role, location)
    salt = SecureRandom.hex(16)
    hash = hash_password(password, salt)
    {
      'id' => SecureRandom.uuid,
      'username' => username,
      'password_salt' => salt,
      'password_hash' => hash,
      'full_name' => full_name,
      'role' => role,
      'location' => location,
      'created_at' => Time.now.utc.iso8601
    }
  end

  def read_raw
    JSON.parse(File.read(@path, encoding: 'UTF-8'))
  rescue StandardError
    { 'users' => [], 'sessions' => {}, 'reports' => [] }
  end

  def write_raw(data)
    tmp = "#{@path}.tmp"
    File.write(tmp, JSON.pretty_generate(data), encoding: 'UTF-8')
    File.rename(tmp, @path)
  end
end

STORE = DataStore.new(STORE_PATH)
RUNTIME_CONFIG = {
  gemini_api_key: ENV['GEMINI_API_KEY'].to_s.strip,
  gemini_model: DEFAULT_GEMINI_MODEL
}
CONFIG_MUTEX = Mutex.new

def active_gemini_key
  CONFIG_MUTEX.synchronize { RUNTIME_CONFIG[:gemini_api_key] }
end

def active_gemini_model
  CONFIG_MUTEX.synchronize { RUNTIME_CONFIG[:gemini_model] }
end

def mask_key(key)
  return nil if key.nil? || key.empty?
  return '****' if key.length <= 8

  "#{key[0, 4]}...#{key[-4, 4]}"
end

def parse_json_body(req)
  body = req.body.to_s
  return {} if body.strip.empty?

  JSON.parse(body)
rescue JSON::ParserError
  nil
end

def send_json(res, status, payload)
  res.status = status
  res['Content-Type'] = 'application/json; charset=utf-8'
  res['Cache-Control'] = 'no-store'
  res.body = JSON.generate(payload)
end

def extract_session_token(req)
  auth = req['Authorization'].to_s
  return auth.sub('Bearer ', '').strip if auth.start_with?('Bearer ')

  cookie = req.cookies.find { |c| c.name == 'netra_session' }
  cookie ? cookie.value : nil
end

def current_user(req)
  token = extract_session_token(req)
  return nil if token.nil? || token.empty?

  data = STORE.read
  session = data['sessions'][token]
  return nil unless session

  user = data['users'].find { |u| u['id'] == session['user_id'] }
  return nil unless user

  sanitize_user(user)
end

def sanitize_user(user)
  {
    'id' => user['id'],
    'username' => user['username'],
    'full_name' => user['full_name'],
    'role' => user['role'],
    'location' => user['location']
  }
end

def require_auth(req, res)
  user = current_user(req)
  unless user
    send_json(res, 401, { 'error' => 'UNAUTHORIZED', 'message' => 'Please sign in to access NetraAI.' })
    return nil
  end
  user
end

def call_gemini_api(contents:, system_instruction: nil, json_mode: false, temperature: 0.3, model_override: nil)
  api_key = active_gemini_key
  if api_key.nil? || api_key.empty?
    return {
      ok: false,
      status: 400,
      error: 'GEMINI_API_KEY_MISSING',
      message: 'No Gemini API key is configured. Click "Gemini API Key" in the top bar to connect your key, or set GEMINI_API_KEY in .env / Cloud Run Secrets.'
    }
  end

  model = model_override || active_gemini_model
  uri = URI("https://generativelanguage.googleapis.com/v1beta/models/#{URI.encode_www_form_component(model)}:generateContent?key=#{URI.encode_www_form_component(api_key)}")

  body = {
    'contents' => contents,
    'generationConfig' => {
      'temperature' => temperature
    }
  }

  if system_instruction && !system_instruction.empty?
    body['systemInstruction'] = {
      'parts' => [{ 'text' => system_instruction }]
    }
  end

  body['generationConfig']['responseMimeType'] = 'application/json' if json_mode

  http = Net::HTTP.new(uri.host, uri.port)
  http.use_ssl = true
  http.open_timeout = 15
  http.read_timeout = 60

  request = Net::HTTP::Post.new(uri.request_uri)
  request['Content-Type'] = 'application/json'
  request.body = JSON.generate(body)

  response = http.request(request)
  parsed = begin
    JSON.parse(response.body)
  rescue StandardError
    {}
  end

  unless response.is_a?(Net::HTTPSuccess)
    err_msg = parsed.dig('error', 'message') || "Gemini API returned HTTP #{response.code}"
    if model_override.nil? && model != 'gemini-3.5-flash-lite' &&
       (err_msg.include?('no longer available') || err_msg.include?('not found for API version'))
      CONFIG_MUTEX.synchronize { RUNTIME_CONFIG[:gemini_model] = 'gemini-3.5-flash-lite' }
      return call_gemini_api(
        contents: contents,
        system_instruction: system_instruction,
        json_mode: json_mode,
        temperature: temperature,
        model_override: 'gemini-3.5-flash-lite'
      )
    end
    return {
      ok: false,
      status: [400, 403].include?(response.code.to_i) ? 400 : 502,
      error: 'GEMINI_API_ERROR',
      message: err_msg
    }
  end

  text = parsed.dig('candidates', 0, 'content', 'parts')&.map { |p| p['text'] }&.compact&.join("\n").to_s
  if text.empty?
    return {
      ok: false,
      status: 502,
      error: 'GEMINI_EMPTY_RESPONSE',
      message: 'Gemini returned an empty response. Please try again with a clearer input.'
    }
  end

  { ok: true, text: text, model: model }
rescue StandardError => e
  {
    ok: false,
    status: 502,
    error: 'GEMINI_NETWORK_ERROR',
    message: "Failed to reach Gemini API: #{e.message}"
  }
end

LANGUAGE_LABELS = {
  'hi' => 'Hindi (Devanagari script)',
  'ur' => 'Urdu (Perso-Arabic Urdu script)',
  'te' => 'Telugu (Telugu script)',
  'ta' => 'Tamil (Tamil script)',
  'bn' => 'Bengali (Bengali script)',
  'mr' => 'Marathi (Devanagari script)',
  'gu' => 'Gujarati (Gujarati script)',
  'kn' => 'Kannada (Kannada script)',
  'ml' => 'Malayalam (Malayalam script)',
  'pa' => 'Punjabi (Gurmukhi script)',
  'en' => 'English (simple rural-friendly English)'
}.freeze

MIME_TYPES = {
  '.html' => 'text/html; charset=utf-8',
  '.css' => 'text/css; charset=utf-8',
  '.js' => 'application/javascript; charset=utf-8',
  '.json' => 'application/json; charset=utf-8',
  '.svg' => 'image/svg+xml',
  '.png' => 'image/png',
  '.jpg' => 'image/jpeg',
  '.jpeg' => 'image/jpeg',
  '.ico' => 'image/x-icon'
}.freeze

server = WEBrick::HTTPServer.new(
  Port: PORT,
  BindAddress: '0.0.0.0',
  Logger: WEBrick::Log.new($stderr, WEBrick::Log::INFO),
  AccessLog: [[$stderr, WEBrick::AccessLog::COMMON_LOG_FORMAT]]
)

# Health & status
server.mount_proc '/api/health' do |_req, res|
  key = active_gemini_key
  send_json(res, 200, {
    'status' => 'ok',
    'service' => 'NetraAI',
    'gemini_configured' => !key.nil? && !key.empty?,
    'gemini_key_masked' => mask_key(key),
    'gemini_model' => active_gemini_model,
    'timestamp' => Time.now.utc.iso8601
  })
end

# Auth: current user
server.mount_proc '/api/auth/me' do |req, res|
  user = current_user(req)
  if user
    send_json(res, 200, { 'authenticated' => true, 'user' => user })
  else
    send_json(res, 200, { 'authenticated' => false, 'user' => nil })
  end
end

# Auth: login
server.mount_proc '/api/auth/login' do |req, res|
  next send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' }) unless req.request_method == 'POST'

  payload = parse_json_body(req)
  next send_json(res, 400, { 'error' => 'INVALID_JSON' }) unless payload

  username = payload['username'].to_s.strip.downcase
  password = payload['password'].to_s

  if username.empty? || password.empty?
    next send_json(res, 400, { 'error' => 'MISSING_CREDENTIALS', 'message' => 'Username and password are required.' })
  end

  user_record = STORE.read['users'].find { |u| u['username'].downcase == username }
  unless user_record
    next send_json(res, 401, { 'error' => 'INVALID_CREDENTIALS', 'message' => 'Invalid username or password.' })
  end

  candidate_hash = hash_password(password, user_record['password_salt'])
  unless secure_compare(candidate_hash, user_record['password_hash'])
    next send_json(res, 401, { 'error' => 'INVALID_CREDENTIALS', 'message' => 'Invalid username or password.' })
  end

  token = SecureRandom.hex(32)
  STORE.transaction do |data|
    data['sessions'][token] = {
      'user_id' => user_record['id'],
      'created_at' => Time.now.utc.iso8601
    }
  end

  res['Set-Cookie'] = "netra_session=#{token}; Path=/; HttpOnly; SameSite=Lax"

  send_json(res, 200, {
    'authenticated' => true,
    'token' => token,
    'user' => sanitize_user(user_record)
  })
end

# Auth: register
server.mount_proc '/api/auth/register' do |req, res|
  next send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' }) unless req.request_method == 'POST'

  payload = parse_json_body(req)
  next send_json(res, 400, { 'error' => 'INVALID_JSON' }) unless payload

  username = payload['username'].to_s.strip.downcase
  password = payload['password'].to_s
  full_name = payload['full_name'].to_s.strip
  role = payload['role'].to_s.strip
  location = payload['location'].to_s.strip

  if username.empty? || password.length < 4 || full_name.empty?
    next send_json(res, 400, {
      'error' => 'VALIDATION_ERROR',
      'message' => 'Full name, username, and password (min 4 chars) are required.'
    })
  end

  role = 'ASHA Health Worker' if role.empty?
  location = 'Rural Primary Health Centre' if location.empty?

  created = nil
  duplicate = false
  token = SecureRandom.hex(32)

  STORE.transaction do |data|
    if data['users'].any? { |u| u['username'].downcase == username }
      duplicate = true
    else
      salt = SecureRandom.hex(16)
      created = {
        'id' => SecureRandom.uuid,
        'username' => username,
        'password_salt' => salt,
        'password_hash' => hash_password(password, salt),
        'full_name' => full_name,
        'role' => role,
        'location' => location,
        'created_at' => Time.now.utc.iso8601
      }
      data['users'] << created
      data['sessions'][token] = {
        'user_id' => created['id'],
        'created_at' => Time.now.utc.iso8601
      }
    end
  end

  if duplicate
    next send_json(res, 409, { 'error' => 'USERNAME_TAKEN', 'message' => 'That username already exists.' })
  end

  res['Set-Cookie'] = "netra_session=#{token}; Path=/; HttpOnly; SameSite=Lax"

  send_json(res, 201, {
    'authenticated' => true,
    'token' => token,
    'user' => sanitize_user(created)
  })
end

# Auth: logout
server.mount_proc '/api/auth/logout' do |req, res|
  token = extract_session_token(req)
  if token && !token.empty?
    STORE.transaction do |data|
      data['sessions'].delete(token)
    end
  end

  res['Set-Cookie'] = 'netra_session=; Path=/; Max-Age=0; HttpOnly; SameSite=Lax'
  send_json(res, 200, { 'authenticated' => false })
end

# Config: set, verify, or clear Gemini API key in runtime memory / local .env (never written to code)
server.mount_proc '/api/config/gemini-key' do |req, res|
  user = require_auth(req, res)
  next unless user

  if req.request_method == 'POST'
    payload = parse_json_body(req)
    next send_json(res, 400, { 'error' => 'INVALID_JSON' }) unless payload

    new_key = payload['apiKey'].to_s.strip
    new_model = payload['model'].to_s.strip
    verify = payload['verify'] != false
    save_to_env = payload['saveToEnv'] != false

    prev_key = active_gemini_key
    prev_model = active_gemini_model

    CONFIG_MUTEX.synchronize do
      RUNTIME_CONFIG[:gemini_api_key] = new_key unless payload['apiKey'].nil?
      RUNTIME_CONFIG[:gemini_model] = new_model unless new_model.empty?
    end

    if verify && !active_gemini_key.empty?
      test_res = call_gemini_api(
        temperature: 0.1,
        contents: [{ 'role' => 'user', 'parts' => [{ 'text' => 'Reply with: Connected.' }] }]
      )
      unless test_res[:ok]
        CONFIG_MUTEX.synchronize do
          RUNTIME_CONFIG[:gemini_api_key] = prev_key
          RUNTIME_CONFIG[:gemini_model] = prev_model
        end
        next send_json(res, test_res[:status], {
          'ok' => false,
          'error' => test_res[:error],
          'message' => test_res[:message]
        })
      end
    end

    active = active_gemini_key
    if save_to_env && ENV['K_SERVICE'].nil? && !active.empty?
      env_path = File.join(APP_ROOT, '.env')
      File.write(env_path, "GEMINI_API_KEY=#{active}\nGEMINI_MODEL=#{active_gemini_model}\nPORT=#{PORT}\n", encoding: 'UTF-8')
    end

    send_json(res, 200, {
      'ok' => true,
      'gemini_configured' => !active.nil? && !active.empty?,
      'gemini_key_masked' => mask_key(active),
      'gemini_model' => active_gemini_model
    })
  elsif req.request_method == 'DELETE'
    CONFIG_MUTEX.synchronize do
      RUNTIME_CONFIG[:gemini_api_key] = ENV['GEMINI_API_KEY'].to_s.strip
    end
    active = active_gemini_key
    send_json(res, 200, {
      'gemini_configured' => !active.nil? && !active.empty?,
      'gemini_key_masked' => mask_key(active),
      'gemini_model' => active_gemini_model
    })
  else
    send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' })
  end
end

# Config: test Gemini connection
server.mount_proc '/api/config/test-gemini' do |req, res|
  user = require_auth(req, res)
  next unless user
  next send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' }) unless req.request_method == 'POST'

  gemini_res = call_gemini_api(
    temperature: 0.1,
    contents: [{ 'role' => 'user', 'parts' => [{ 'text' => 'Reply with: NetraAI Gemini live connection verified.' }] }]
  )

  if gemini_res[:ok]
    send_json(res, 200, { 'ok' => true, 'model' => gemini_res[:model], 'reply' => gemini_res[:text] })
  else
    send_json(res, gemini_res[:status], { 'ok' => false, 'error' => gemini_res[:error], 'message' => gemini_res[:message] })
  end
end

# Eye Screening endpoint (Multimodal Vision + Reasoning -> Triage + Local Voice Script + Referral)
server.mount_proc '/api/screen' do |req, res|
  user = require_auth(req, res)
  next unless user
  next send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' }) unless req.request_method == 'POST'

  payload = parse_json_body(req)
  next send_json(res, 400, { 'error' => 'INVALID_JSON' }) unless payload

  image_b64 = payload['imageBase64'].to_s.strip
  mime_type = payload['mimeType'].to_s.strip
  mime_type = 'image/jpeg' if mime_type.empty?

  if image_b64.start_with?('data:')
    header, b64_part = image_b64.split(',', 2)
    mime_type = Regexp.last_match(1) if header && header =~ %r{data:([^;]+);base64}
    image_b64 = b64_part.to_s
  end

  if image_b64.empty?
    next send_json(res, 400, { 'error' => 'MISSING_IMAGE', 'message' => 'Please upload an eye photo before running screening.' })
  end

  patient_name = payload['patientName'].to_s.strip
  patient_name = 'Anonymous Villager' if patient_name.empty?
  patient_age = payload['patientAge'].to_s.strip
  village = payload['village'].to_s.strip
  diabetes_years = payload['diabetesYears'].to_s.strip
  blood_sugar = payload['bloodSugar'].to_s.strip
  symptoms = Array(payload['symptoms']).map(&:to_s).reject(&:empty?)
  language_code = payload['language'].to_s.strip.downcase
  language_code = 'hi' unless LANGUAGE_LABELS.key?(language_code)
  language_desc = LANGUAGE_LABELS[language_code]

  system_instruction = <<~PROMPT
    You are NetraAI, a rural diabetic eye disease screening assistant supporting ASHA and community health workers in India.
    CRITICAL SAFETY RULE: You provide preliminary screening triage support ONLY, never a definitive medical diagnosis.
    Analyze the uploaded eye image together with the patient's clinical history (age, diabetes duration, blood sugar, symptoms).
    If the image is blurry, poorly lit, or not an eye/retinal photograph, note that clearly in warningSigns and recommend re-capture or clinical check; if diabetic eye risk factors (long diabetes duration, blurred vision, floaters, microaneurysms, hemorrhages, exudates, neovascularization, redness/cataract/lesions) are present, assign riskLevel appropriately.
    Every "Urgent" case MUST instruct immediate referral to an ophthalmologist or eye hospital.

    Return ONLY valid JSON with this exact schema:
    {
      "riskLevel": "Low" | "Moderate" | "Urgent",
      "riskScore": integer from 1 to 100,
      "imageQuality": "Good" | "Fair" | "Poor",
      "warningSigns": ["short observable sign or clinical risk factor 1", "..."],
      "simpleExplanation": "2-3 sentences in simple everyday English explaining what was noticed and why the risk level was chosen.",
      "patientVoiceScript": "3-4 warm, clear, reassuring sentences in #{language_desc} telling the patient their risk level and exact next steps.",
      "patientVoiceFallback": "The exact same patientVoiceScript written in Devanagari script if language is Urdu or Marathi, or easy phonetic Latin transliteration for other non-English languages (or identical text if English) so a standard speech synthesizer can pronounce it clearly.",
      "nextSteps": ["concrete action 1", "concrete action 2", "concrete action 3"],
      "doctorReferralSummary": "Concise clinical note for an ophthalmologist summarizing patient age, diabetes history, symptoms, visual observations, and urgency.",
      "disclaimer": "Screening support only, not a medical diagnosis. Consult an eye specialist for confirmed evaluation."
    }
  PROMPT

  clinical_context = <<~INFO
    Patient screening details:
    - Patient Name / ID: #{patient_name}
    - Age: #{patient_age.empty? ? 'Not provided' : "#{patient_age} years"}
    - Village / PHC: #{village.empty? ? user['location'] : village}
    - Years with Diabetes: #{diabetes_years.empty? ? 'Not provided' : "#{diabetes_years} years"}
    - Recent Blood Sugar / HbA1c: #{blood_sugar.empty? ? 'Not provided' : blood_sugar}
    - Reported Symptoms: #{symptoms.empty? ? 'None reported' : symptoms.join(', ')}
    - Preferred Patient Voice Language: #{language_desc}
    - Screened By: #{user['full_name']} (#{user['role']})
  INFO

  gemini_res = call_gemini_api(
    system_instruction: system_instruction,
    json_mode: true,
    temperature: 0.2,
    contents: [
      {
        'role' => 'user',
        'parts' => [
          { 'text' => clinical_context },
          {
            'inlineData' => {
              'mimeType' => mime_type,
              'data' => image_b64
            }
          }
        ]
      }
    ]
  )

  unless gemini_res[:ok]
    next send_json(res, gemini_res[:status], {
      'error' => gemini_res[:error],
      'message' => gemini_res[:message]
    })
  end

  parsed_ai = begin
    raw = gemini_res[:text].strip
    raw = raw.gsub(/\A```json\s*/i, '').gsub(/```\z/, '').strip
    JSON.parse(raw)
  rescue JSON::ParserError
    nil
  end

  unless parsed_ai.is_a?(Hash)
    next send_json(res, 502, {
      'error' => 'GEMINI_PARSE_ERROR',
      'message' => 'Gemini returned an unexpected format. Please retry.',
      'raw' => gemini_res[:text]
    })
  end

  risk_level = parsed_ai['riskLevel'].to_s.capitalize
  risk_level = 'Moderate' unless %w[Low Moderate Urgent].include?(risk_level)

  report = {
    'id' => "NTR-#{Time.now.strftime('%Y%m%d')}-#{SecureRandom.hex(3).upcase}",
    'created_at' => Time.now.utc.iso8601,
    'screened_by' => user['full_name'],
    'screened_by_role' => user['role'],
    'patient_name' => patient_name,
    'patient_age' => patient_age,
    'village' => village.empty? ? user['location'] : village,
    'diabetes_years' => diabetes_years,
    'blood_sugar' => blood_sugar,
    'symptoms' => symptoms,
    'language' => language_code,
    'model' => gemini_res[:model],
    'status' => risk_level == 'Urgent' ? 'Referred to Specialist' : 'Completed',
    'doctor_notes' => '',
    'image_preview' => "data:#{mime_type};base64,#{image_b64}",
    'result' => {
      'riskLevel' => risk_level,
      'riskScore' => (parsed_ai['riskScore'] || (risk_level == 'Urgent' ? 85 : risk_level == 'Moderate' ? 52 : 18)).to_i.clamp(1, 100),
      'imageQuality' => parsed_ai['imageQuality'] || 'Fair',
      'warningSigns' => Array(parsed_ai['warningSigns']).map(&:to_s),
      'simpleExplanation' => parsed_ai['simpleExplanation'].to_s,
      'patientVoiceScript' => parsed_ai['patientVoiceScript'].to_s,
      'patientVoiceFallback' => parsed_ai['patientVoiceFallback'].to_s,
      'nextSteps' => Array(parsed_ai['nextSteps']).map(&:to_s),
      'doctorReferralSummary' => parsed_ai['doctorReferralSummary'].to_s,
      'disclaimer' => parsed_ai['disclaimer'].to_s.empty? ? 'Screening support only, not a medical diagnosis.' : parsed_ai['disclaimer'].to_s
    }
  }

  STORE.transaction do |data|
    data['reports'].unshift(report)
    data['reports'] = data['reports'].first(100)
  end

  send_json(res, 200, { 'report' => report })
end

# Gemini Agent & Text Generator endpoint
server.mount_proc '/api/agent/generate' do |req, res|
  user = require_auth(req, res)
  next unless user
  next send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' }) unless req.request_method == 'POST'

  payload = parse_json_body(req)
  next send_json(res, 400, { 'error' => 'INVALID_JSON' }) unless payload

  prompt = payload['prompt'].to_s.strip
  mode = payload['mode'].to_s.strip
  language_code = payload['language'].to_s.strip.downcase
  language_code = 'en' unless LANGUAGE_LABELS.key?(language_code)
  language_desc = LANGUAGE_LABELS[language_code]
  report_context = payload['reportContext'].to_s.strip

  if prompt.empty?
    next send_json(res, 400, { 'error' => 'MISSING_PROMPT', 'message' => 'Please enter a prompt or question for the Gemini agent.' })
  end

  mode_guide = case mode
               when 'referral_letter'
                 'Draft a clear, structured ophthalmology referral letter from a rural PHC/ASHA team to the nearest eye hospital.'
               when 'patient_counseling'
                 'Write a compassionate, easy-to-understand spoken counseling script for a diabetic villager explaining eye care and follow-up.'
               when 'asha_checklist'
                 'Create a practical step-by-step field screening checklist for an ASHA health worker visiting a village household.'
               when 'village_awareness'
                 'Generate a short community awareness message/announcement for a village health camp about diabetic eye screening.'
               else
                 'Act as a helpful NetraAI clinical screening assistant answering questions about diabetic eye screening, triage follow-up, and rural eye care.'
               end

  system_instruction = <<~PROMPT
    You are the NetraAI Gemini Agent, an AI text generator and health-worker copilot built for rural diabetic eye screening in India.
    Task mode: #{mode_guide}
    Target output language: #{language_desc}.
    Keep medical guidance safe, clear, and responsible: remind users that NetraAI provides screening support, not a definitive diagnosis, and urgent eye symptoms require an ophthalmologist visit.
    Operator: #{user['full_name']} (#{user['role']}, #{user['location']}).

    Return ONLY valid JSON with this schema:
    {
      "text": "The full generated response in #{language_desc}.",
      "speakableFallback": "The same response written in Devanagari if target language is Urdu/Marathi, or easy phonetic Latin transliteration for other regional languages (or identical text if English) for voice playback fallback."
    }
  PROMPT

  full_prompt = prompt
  full_prompt = "Active screening context:\n#{report_context}\n\nRequest:\n#{prompt}" unless report_context.empty?

  gemini_res = call_gemini_api(
    system_instruction: system_instruction,
    json_mode: true,
    temperature: 0.4,
    contents: [
      {
        'role' => 'user',
        'parts' => [{ 'text' => full_prompt }]
      }
    ]
  )

  unless gemini_res[:ok]
    next send_json(res, gemini_res[:status], {
      'error' => gemini_res[:error],
      'message' => gemini_res[:message]
    })
  end

  parsed_agent = begin
    raw = gemini_res[:text].strip.gsub(/\A```json\s*/i, '').gsub(/```\z/, '').strip
    JSON.parse(raw)
  rescue JSON::ParserError
    nil
  end

  generated_text = parsed_agent.is_a?(Hash) && !parsed_agent['text'].to_s.empty? ? parsed_agent['text'].to_s : gemini_res[:text]
  speakable_fallback = parsed_agent.is_a?(Hash) ? parsed_agent['speakableFallback'].to_s : ''

  send_json(res, 200, {
    'text' => generated_text,
    'speakableFallback' => speakable_fallback,
    'model' => gemini_res[:model],
    'language' => language_code,
    'mode' => mode.empty? ? 'chat' : mode,
    'generated_at' => Time.now.utc.iso8601
  })
end

# Reports collection & single-report updates
server.mount_proc '/api/reports' do |req, res|
  user = require_auth(req, res)
  next unless user

  path_suffix = req.path.sub(%r{\A/api/reports/?}, '')

  if path_suffix.empty? && req.request_method == 'GET'
    reports = STORE.read['reports']
    stats = {
      'total' => reports.length,
      'low' => reports.count { |r| r.dig('result', 'riskLevel') == 'Low' },
      'moderate' => reports.count { |r| r.dig('result', 'riskLevel') == 'Moderate' },
      'urgent' => reports.count { |r| r.dig('result', 'riskLevel') == 'Urgent' },
      'referred' => reports.count { |r| r['status'] == 'Referred to Specialist' }
    }
    send_json(res, 200, { 'reports' => reports, 'stats' => stats })
  elsif !path_suffix.empty? && req.request_method == 'PATCH'
    payload = parse_json_body(req)
    next send_json(res, 400, { 'error' => 'INVALID_JSON' }) unless payload

    updated_report = nil
    STORE.transaction do |data|
      found = data['reports'].find { |r| r['id'] == path_suffix }
      if found
        found['status'] = payload['status'].to_s.strip unless payload['status'].to_s.strip.empty?
        found['doctor_notes'] = payload['doctor_notes'].to_s unless payload['doctor_notes'].nil?
        found['reviewed_by'] = user['full_name']
        found['reviewed_at'] = Time.now.utc.iso8601
        updated_report = found
      end
    end

    if updated_report
      send_json(res, 200, { 'report' => updated_report })
    else
      send_json(res, 404, { 'error' => 'NOT_FOUND', 'message' => 'Report not found.' })
    end
  elsif !path_suffix.empty? && req.request_method == 'DELETE'
    deleted = false
    STORE.transaction do |data|
      before = data['reports'].length
      data['reports'].reject! { |r| r['id'] == path_suffix }
      deleted = data['reports'].length < before
    end
    if deleted
      send_json(res, 200, { 'deleted' => true })
    else
      send_json(res, 404, { 'error' => 'NOT_FOUND' })
    end
  else
    send_json(res, 405, { 'error' => 'METHOD_NOT_ALLOWED' })
  end
end

# Static files fallback
server.mount_proc '/' do |req, res|
  rel = req.path == '/' ? 'index.html' : req.path.sub(%r{\A/}, '')
  clean = File.expand_path(rel, PUBLIC_DIR)
  unless clean.start_with?(PUBLIC_DIR)
    res.status = 403
    res.body = 'Forbidden'
    next
  end

  target = File.file?(clean) ? clean : File.join(PUBLIC_DIR, 'index.html')
  ext = File.extname(target).downcase
  res.status = 200
  res['Content-Type'] = MIME_TYPES[ext] || 'application/octet-stream'
  res.body = File.binread(target)
end

trap('INT') { server.shutdown }
trap('TERM') { server.shutdown }

server.start
