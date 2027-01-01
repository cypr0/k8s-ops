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
	// Text only: no image, speech or audio models are connected.
	'image_enabled' => false,
	'stt_enabled' => false,
	'tts_enabled' => false,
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
