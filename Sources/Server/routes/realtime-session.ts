import { Router, Request, Response } from 'express'

const router = Router()

/**
 * POST /api/realtime/session
 *
 * Mint an ephemeral session key for voice (OpenAI Realtime or Grok voice 2).
 * The server holds the long-lived API key, returns an ephemeral key to the client.
 *
 * Request body:
 * {
 *   "provider": "openai" | "xai",
 *   "model": "gpt-realtime-2.1-mini" | "grok-voice-2" (optional),
 *   "voice": "alloy" | "echo" | "eve" (optional, Grok only)
 * }
 *
 * Response (OpenAI):
 * {
 *   "value": "ek_xxx",
 *   "model": "gpt-realtime-2.1-mini"
 * }
 *
 * Response (Grok):
 * {
 *   "value": "ephemeral_key_xxx",
 *   "wsUrl": "wss://api.grok.com/..."
 * }
 */
router.post('/realtime/session', async (req: Request, res: Response) => {
  try {
    const { provider, model, voice } = req.body

    if (!provider || !['openai', 'xai'].includes(provider)) {
      return res.status(400).json({
        error: 'Missing or invalid provider. Use "openai" or "xai".',
      })
    }

    if (provider === 'openai') {
      return await handleOpenAISession(req, res, model)
    } else {
      return await handleXaiSession(req, res, model, voice)
    }
  } catch (error) {
    console.error('[voice] session mint error:', error)
    res.status(500).json({
      error: error instanceof Error ? error.message : 'Session creation failed',
    })
  }
})

/**
 * Mint an ephemeral key from OpenAI Realtime API
 * Docs: https://platform.openai.com/docs/guides/realtime
 */
async function handleOpenAISession(
  req: Request,
  res: Response,
  modelOverride?: string,
): Promise<void> {
  const apiKey = process.env.OPENAI_API_KEY
  if (!apiKey) {
    res.status(500).json({ error: 'OPENAI_API_KEY not configured' })
    return
  }

  const model = modelOverride ?? 'gpt-realtime-2.1-mini'

  try {
    // Call OpenAI to get ephemeral key
    // The General Availability (GA) endpoint is /v1/realtime/sessions
    const response = await fetch('https://api.openai.com/v1/realtime/sessions', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${apiKey}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model,
        expires_at: Math.floor(Date.now() / 1000) + 3600, // 1 hour expiry
      }),
    })

    if (!response.ok) {
      const text = await response.text()
      console.error('[voice] OpenAI session error:', text)
      res.status(response.status).json({
        error: `OpenAI returned ${response.status}`,
        details: text,
      })
      return
    }

    const session = (await response.json()) as {
      id?: string
      client_secret?: { value: string; expires_at: number }
      model?: string
    }

    const ephemeralKey = session.client_secret?.value
    if (!ephemeralKey) {
      res.status(500).json({ error: 'No ephemeral key in OpenAI response' })
      return
    }

    console.log('[voice] OpenAI session created:', model)
    res.json({
      value: ephemeralKey,
      model: session.model ?? model,
    })
  } catch (error) {
    console.error('[voice] OpenAI fetch error:', error)
    res.status(500).json({
      error: error instanceof Error ? error.message : 'Failed to create OpenAI session',
    })
  }
}

/**
 * Mint an ephemeral key from xAI Grok voice API
 * Similar pattern but returns WebSocket URL instead of SDP exchange
 */
async function handleXaiSession(
  req: Request,
  res: Response,
  modelOverride?: string,
  voiceOverride?: string,
): Promise<void> {
  const apiKey = process.env.XAI_API_KEY
  if (!apiKey) {
    res.status(500).json({ error: 'XAI_API_KEY not configured' })
    return
  }

  const model = modelOverride ?? 'grok-voice-2'
  const voice = voiceOverride ?? 'eve'

  try {
    // Call xAI to get ephemeral key + WebSocket URL
    // (Placeholder URL — actual endpoint would be provided by xAI)
    const response = await fetch('https://api.grok.com/v1/voice/sessions', {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${apiKey}`,
        'Content-Type': 'application/json',
      },
      body: JSON.stringify({
        model,
        voice,
        expires_at: Math.floor(Date.now() / 1000) + 3600,
      }),
    })

    if (!response.ok) {
      const text = await response.text()
      console.error('[voice] xAI session error:', text)
      res.status(response.status).json({
        error: `xAI returned ${response.status}`,
      })
      return
    }

    const session = (await response.json()) as {
      value?: string
      ws_url?: string
      model?: string
      voice?: string
    }

    const ephemeralKey = session.value
    const wsUrl = session.ws_url
    if (!ephemeralKey || !wsUrl) {
      res.status(500).json({ error: 'No ephemeral key or WebSocket URL in xAI response' })
      return
    }

    console.log('[voice] xAI session created:', model)
    res.json({
      value: ephemeralKey,
      wsUrl,
      model: session.model ?? model,
      voice: session.voice ?? voice,
    })
  } catch (error) {
    console.error('[voice] xAI fetch error:', error)
    res.status(500).json({
      error: error instanceof Error ? error.message : 'Failed to create xAI session',
    })
  }
}

export default router
