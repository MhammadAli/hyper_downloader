const MAX_DURATION_SECONDS = 900; // 15 minutes
const MAX_UPLOAD_BYTES = 15 * 1024 * 1024; // 15 MB

const CORS_HEADERS = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Methods': 'GET, POST, OPTIONS',
  'Access-Control-Allow-Headers': 'Content-Type, X-Video-Duration-Seconds',
};

function jsonResponse(body, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      ...CORS_HEADERS,
    },
  });
}

export default {
  async fetch(request, env) {
    if (request.method === 'OPTIONS') {
      return new Response(null, { status: 204, headers: CORS_HEADERS });
    }

    const url = new URL(request.url);

    if (request.method === 'GET' && url.pathname === '/health') {
      return jsonResponse({
        status: 'ok',
        max_duration_seconds: MAX_DURATION_SECONDS,
      });
    }

    if (request.method === 'POST' && url.pathname === '/v1/transcribe') {
      return handleTranscribe(request, env);
    }

    if (request.method === 'POST' && url.pathname === '/v1/translate') {
      return handleTranslate(request, env);
    }

    return jsonResponse({ error: { message: 'Not found' } }, 404);
  },
};

async function handleTranscribe(request, env) {
  if (!env.GROQ_API_KEY) {
    return jsonResponse(
      { error: { message: 'Proxy GROQ_API_KEY secret is not configured.' } },
      500,
    );
  }

  const durationHeader = Number(
    request.headers.get('X-Video-Duration-Seconds') || '0',
  );
  if (Number.isFinite(durationHeader) && durationHeader > MAX_DURATION_SECONDS) {
    return jsonResponse(
      {
        error: {
          message: `Free proxy supports videos up to ${MAX_DURATION_SECONDS / 60} minutes.`,
        },
      },
      413,
    );
  }

  const contentLength = Number(request.headers.get('Content-Length') || '0');
  if (Number.isFinite(contentLength) && contentLength > MAX_UPLOAD_BYTES) {
    return jsonResponse(
      { error: { message: 'Uploaded audio exceeds 15 MB proxy limit.' } },
      413,
    );
  }

  const rawBody = await request.arrayBuffer();
  if (rawBody.byteLength > MAX_UPLOAD_BYTES) {
    return jsonResponse(
      { error: { message: 'Uploaded audio exceeds 15 MB proxy limit.' } },
      413,
    );
  }

  const contentType = request.headers.get('Content-Type') || '';
  const upstream = await fetch(
    'https://api.groq.com/openai/v1/audio/transcriptions',
    {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${env.GROQ_API_KEY}`,
        'Content-Type': contentType,
      },
      body: rawBody,
    },
  );

  if (upstream.status === 429) {
    return jsonResponse(
      {
        error: {
          message:
            'Daily free transcription quota reached. Please try again later or add your own free API key in Settings.',
        },
      },
      429,
    );
  }

  const upstreamText = await upstream.text();
  return new Response(upstreamText, {
    status: upstream.status,
    headers: {
      'Content-Type': 'application/json; charset=utf-8',
      ...CORS_HEADERS,
    },
  });
}

async function handleTranslate(request, env) {
  let payload;
  try {
    payload = await request.json();
  } catch {
    return jsonResponse({ error: { message: 'Invalid JSON request body.' } }, 400);
  }

  const cues = Array.isArray(payload?.cues) ? payload.cues : [];
  if (cues.length === 0) {
    return jsonResponse({ cues: [] });
  }
  if (cues.length > 60) {
    return jsonResponse(
      { error: { message: 'Batch size cannot exceed 60 cues per request.' } },
      400,
    );
  }

  const style =
    payload?.style === 'egyptian_arabic'
      ? 'egyptian_arabic'
      : 'standard_arabic';
  const keepTech = payload?.keep_tech_terms_in_english !== false;
  const sourceLang =
    typeof payload?.source_language === 'string'
      ? payload.source_language.trim()
      : '';

  const dialectRule =
    style === 'egyptian_arabic'
      ? 'Translate naturally into conversational Egyptian Arabic (العامية المصرية), concise for video subtitles.'
      : 'Translate cleanly into clear, natural Modern Standard Arabic (العربية الفصحى المعاصرة). Do NOT use regional slang.';
  const techRule = keepTech
    ? 'Keep software, programming, engineering, AI, and brand/product technical terms in English as-is (e.g. API, Flutter, Docker, Backend, Framework, Git, Server, Database, AI, Prompt) inside the Arabic text.'
    : 'Translate technical terms into natural Arabic.';
  const sourceNote = sourceLang ? `Source language hint: ${sourceLang}. ` : '';

  const systemPrompt =
    `${sourceNote}You are a professional subtitle translator. ${dialectRule} ${techRule} ` +
    'If the source text is already Arabic, clean up spelling/ASR mistakes into the requested Arabic style. ' +
    'Keep each cue concise for 1-2 lines. Return ONLY valid JSON: {"cues":[{"index":1,"text":"..."}]} preserving exact index numbers.';

  if (env.GEMINI_API_KEY) {
    const geminiResp = await fetch(
      'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent',
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          'x-goog-api-key': env.GEMINI_API_KEY,
        },
        body: JSON.stringify({
          systemInstruction: { parts: [{ text: systemPrompt }] },
          contents: [
            { role: 'user', parts: [{ text: JSON.stringify({ cues }) }] },
          ],
          generationConfig: {
            temperature: 0.2,
            responseMimeType: 'application/json',
            responseSchema: {
              type: 'OBJECT',
              properties: {
                cues: {
                  type: 'ARRAY',
                  items: {
                    type: 'OBJECT',
                    properties: {
                      index: { type: 'INTEGER' },
                      text: { type: 'STRING' },
                    },
                    required: ['index', 'text'],
                  },
                },
              },
              required: ['cues'],
            },
          },
        }),
      },
    );

    if (geminiResp.status === 429) {
      return jsonResponse(
        {
          error: {
            message:
              'Daily free translation quota reached. Add your own free Gemini/Groq API key in Settings.',
          },
        },
        429,
      );
    }

    if (!geminiResp.ok) {
      const errText = await geminiResp.text();
      return new Response(errText, {
        status: geminiResp.status,
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          ...CORS_HEADERS,
        },
      });
    }

    const geminiJson = await geminiResp.json();
    const outText =
      geminiJson?.candidates?.[0]?.content?.parts?.[0]?.text || '{"cues":[]}';
    return new Response(outText, {
      status: 200,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        ...CORS_HEADERS,
      },
    });
  }

  if (env.GROQ_API_KEY) {
    const groqResp = await fetch(
      'https://api.groq.com/openai/v1/chat/completions',
      {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${env.GROQ_API_KEY}`,
        },
        body: JSON.stringify({
          model: 'llama-3.3-70b-versatile',
          temperature: 0.2,
          response_format: { type: 'json_object' },
          messages: [
            { role: 'system', content: systemPrompt },
            { role: 'user', content: JSON.stringify({ cues }) },
          ],
        }),
      },
    );

    if (groqResp.status === 429) {
      return jsonResponse(
        {
          error: {
            message:
              'Daily free translation quota reached. Add your own free API key in Settings.',
          },
        },
        429,
      );
    }

    if (!groqResp.ok) {
      const errText = await groqResp.text();
      return new Response(errText, {
        status: groqResp.status,
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          ...CORS_HEADERS,
        },
      });
    }

    const groqJson = await groqResp.json();
    const outText = groqJson?.choices?.[0]?.message?.content || '{"cues":[]}';
    return new Response(outText, {
      status: 200,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        ...CORS_HEADERS,
      },
    });
  }

  return jsonResponse(
    {
      error: {
        message: 'Proxy GEMINI_API_KEY or GROQ_API_KEY secret is not configured.',
      },
    },
    500,
  );
}
