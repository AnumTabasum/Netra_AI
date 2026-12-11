# NetraAI — Eye Screening for Every Village

NetraAI is a live diabetic eye screening web application built for ASHA and community health workers in rural India.

## Features
- **Authentication & Roles**: Sign in or register as an ASHA Health Worker, Community Health Officer, or Ophthalmologist (demo credentials: `asha` / `netra2026` and `doctor` / `netra2026`).
- **Navigation & Progress Bars**: Responsive top navigation bar with live Gemini API status indicator, 4-step screening workflow bar (`Capture` → `Analyse` → `Triage` → `Speak`), and risk severity bar.
- **Eye Image Upload & Clinical History**: Drag-and-drop, file picker, and mobile camera capture (`capture="environment"`) combined with patient age, village, diabetes duration, blood sugar, and eye symptoms.
- **Live Gemini Vision Triage & Report Result**: Real Gemini API multimodal calls classify risk (`Low`, `Moderate`, or `Urgent`), spot warning signs, generate a simple-words explanation, doctor referral summary, and printable referral slip using `gemini-3.5-flash-lite`.
- **Voice Guidance in Local Languages**: Speaks the patient guidance script in Hindi, Telugu, Urdu, or English via Web Speech API.
- **Gemini Agent & Text Generator**: Dedicated AI assistant to chat or generate ophthalmology referral letters, patient counseling scripts, ASHA field checklists, and village camp notices.

## Run Locally
```bash
export GEMINI_API_KEY="your_api_key_here"
ruby server.rb
```
Open `http://localhost:8080` in your browser. You can also connect or test your Gemini API key from the **Connect Gemini Key** pill in the top navigation bar without hardcoding any secret in code.

## Deploy to Google Cloud Run
```bash
gcloud run deploy netra-ai \
  --source . \
  --region asia-south1 \
  --allow-unauthenticated \
  --set-secrets GEMINI_API_KEY=GEMINI_API_KEY:latest
```
