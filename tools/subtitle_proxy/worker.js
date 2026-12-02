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
      'https://generativelanguage.googleapis.com/v1beta/models/gemini-3.5-flash-lite:generateContent',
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
      const retryAfter = geminiResp.headers.get('retry-after');
      const upstream429Body = await geminiResp.text();
      const headers = {
        'Content-Type': 'application/json; charset=utf-8',
        ...CORS_HEADERS,
        ...(retryAfter ? { 'Retry-After': retryAfter } : {}),
      };
      if (retryAfter || upstream429Body.toLowerCase().includes('try again in')) {
        return new Response(
          upstream429Body ||
            JSON.stringify({
              error: {
                message: 'Rate limit reached on translation API. Try again shortly.',
              },
            }),
          { status: 429, headers },
        );
      }
      return new Response(
        JSON.stringify({
          error: {
            message:
              'Daily free translation quota reached. Add your own free Gemini/Groq API key in Settings.',
          },
        }),
        { status: 429, headers },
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
    const parts = geminiJson?.candidates?.[0]?.content?.parts;
    const outputPart = Array.isArray(parts)
      ? parts.find((p) => !p?.thought && typeof p?.text === 'string' && p.text.trim()) ||
        parts.find((p) => typeof p?.text === 'string' && p.text.trim())
      : null;
    const rawOut = outputPart?.text || '{"cues":[]}';
    const outText = extractJsonObject(rawOut);
    return new Response(outText, {
      status: 200,
      headers: {
        'Content-Type': 'application/json; charset=utf-8',
        ...CORS_HEADERS,
      },
    });
  }

  if (env.GROQ_API_KEY) {
    const postGroqChat = (useStructuredSchema) =>
      fetch('https://api.groq.com/openai/v1/chat/completions', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Authorization: `Bearer ${env.GROQ_API_KEY}`,
        },
        body: JSON.stringify({
          model: 'openai/gpt-oss-120b',
          temperature: 0.2,
          max_completion_tokens: 2500,
          reasoning_effort: 'low',
          include_reasoning: false,
          ...(useStructuredSchema
            ? {
                response_format: {
                  type: 'json_schema',
                  json_schema: {
                    name: 'subtitle_translation',
                    strict: true,
                    schema: {
                      type: 'object',
                      properties: {
                        cues: {
                          type: 'array',
                          items: {
                            type: 'object',
                            properties: {
                              index: { type: 'integer' },
                              text: { type: 'string' },
                            },
                            required: ['index', 'text'],
                            additionalProperties: false,
                          },
                        },
                      },
                      required: ['cues'],
                      additionalProperties: false,
                    },
                  },
                },
              }
            : {}),
          messages: [
            { role: 'system', content: systemPrompt },
            { role: 'user', content: JSON.stringify({ cues }) },
          ],
        }),
      });

    let groqResp = await postGroqChat(true);
    let errText = '';
    if (groqResp.status === 400) {
      errText = await groqResp.text();
      const lowerErr = errText.toLowerCase();
      if (
        lowerErr.includes('json_validate_failed') ||
        lowerErr.includes('failed to generate json') ||
        lowerErr.includes('failed_generation')
      ) {
        groqResp = await postGroqChat(false);
        errText = '';
      }
    }

    if (groqResp.status === 429) {
      const retryAfter = groqResp.headers.get('retry-after');
      const upstream429Body = await groqResp.text();
      const headers = {
        'Content-Type': 'application/json; charset=utf-8',
        ...CORS_HEADERS,
        ...(retryAfter ? { 'Retry-After': retryAfter } : {}),
      };
      if (retryAfter || upstream429Body.toLowerCase().includes('try again in')) {
        return new Response(
          upstream429Body ||
            JSON.stringify({
              error: {
                message: 'Rate limit reached on translation API. Try again shortly.',
              },
            }),
          { status: 429, headers },
        );
      }
      return new Response(
        JSON.stringify({
          error: {
            message:
              'Daily free translation quota reached. Add your own free API key in Settings.',
          },
        }),
        { status: 429, headers },
      );
    }

    if (!groqResp.ok) {
      if (!errText) {
        errText = await groqResp.text();
      }
      return new Response(errText, {
        status: groqResp.status,
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          ...CORS_HEADERS,
        },
      });
    }

    const groqJson = await groqResp.json();
    const rawOut = groqJson?.choices?.[0]?.message?.content || '{"cues":[]}';
    const outText = extractJsonObject(rawOut);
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

function extractJsonObject(raw) {
  let text = String(raw || '').trim();
  if (text.startsWith('```')) {
    const lines = text.split(/\r?\n/);
    if (lines.length >= 2 && lines[lines.length - 1].trim().startsWith('```')) {
      text = lines.slice(1, -1).join('\n').trim();
    }
  }
  if (!text.startsWith('{') || !text.endsWith('}')) {
    const start = text.indexOf('{');
    const end = text.lastIndexOf('}');
    if (start >= 0 && end > start) {
      text = text.slice(start, end + 1).trim();
    }
  }
  return text || '{"cues":[]}';
}
