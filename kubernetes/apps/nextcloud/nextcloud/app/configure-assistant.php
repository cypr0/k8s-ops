<?php

declare(strict_types=1);

// Connects Nextcloud Assistant to OpenRouter. Run by post-install-job.yaml on
// every pass, so a change made in the admin interface is overwritten.
//
// integration_openai has no occ command for its services and stores the API key
// encrypted with the secret of this installation. That is why this goes through
// the app's own classes instead of `occ config:app:set`.

use OCA\OpenAi\Service\ServiceConfig;
use OCA\OpenAi\Service\ServicesService;
use OCP\App\IAppManager;
use OCP\Server;

// Part of the provider IDs. Changing it drops the users' own keys and choices.
const SERVICE_ID = 'openrouter';

require '/var/www/html/lib/base.php';

$apiKey = trim((string)file_get_contents('/secrets/OPENROUTER_API_KEY'));
if ($apiKey === '') {
	fwrite(STDERR, "OPENROUTER_API_KEY is empty\n");
	exit(1);
}

Server::get(IAppManager::class)->loadApp('integration_openai');

$wanted = ServiceConfig::fromArray(SERVICE_ID, [
	'name' => 'OpenRouter',
	'url' => 'https://openrouter.ai/api/v1',
	'api_key' => $apiKey,
	'text_models' => ['anthropic/claude-haiku-5.5'],
	// Only providers that neither store the request nor train on it.
	'llm_extra_params' => '{"provider":{"zdr":true,"data_collection":"deny"}}',
	// The default of 1000 cuts longer answers off.
	'max_tokens' => 4000,
	// The connector sends the demand above only with text requests. The models
	// below therefore have to be ones that OpenRouter offers solely through
	// providers without data retention. Compare before changing one:
	// https://openrouter.ai/api/v1/models/<model>/endpoints
	// https://openrouter.ai/api/v1/endpoints/zdr
	'image_models' => ['microsoft/mai-image-2.7-flash'],
	'stt_models' => ['mistralai/voxtral-mini-transcribe-3-1'],
	'tts_models' => ['microsoft/mai-voice-2.1-flash'],
	// Voices belong to the model. The names OpenAI uses are rejected.
	'tts_voices' => [
		'de-DE-Mia:MAI-Voice-2.1-Flash',
		'de-DE-Klaus:MAI-Voice-2.1-Flash',
		'en-GB-Emily:MAI-Voice-2.1-Flash',
		'en-GB-Harry:MAI-Voice-2.1-Flash',
	],
	'default_tts_voice' => 'de-DE-Mia:MAI-Voice-2.1-Flash',
	// The text model cannot listen. Spoken chats are transcribed first.
	'multimodal_audio_enabled' => false,
]);

$services = Server::get(ServicesService::class);
$current = $services->getService(SERVICE_ID);
if ($current !== null && $current->jsonSerialize() == $wanted->jsonSerialize()) {
	echo "  OpenRouter: unchanged\n";
	exit(0);
}

$others = array_filter(
	$services->getServices(),
	static fn (ServiceConfig $service): bool => $service->getId() !== SERVICE_ID,
);
$services->setServices([...$others, $wanted]);
echo "  OpenRouter: written\n";
