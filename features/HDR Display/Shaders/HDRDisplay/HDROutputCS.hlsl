/**
 * @file HDROutputCS.hlsl
 * @brief HDR: gamma 2.2 decode, paper-white × (nits/203), BT.2020, PQ. SDR: passthrough + UI.
 */

#include "Common/Color.hlsli"
#include "Common/DisplayMapping.hlsli"
#include "Common/SharedData.hlsli"

Texture2D<float4> SceneTex : register(t0);
Texture2D<float4> UITex : register(t1);
RWTexture2D<float4> HDROutput : register(u0);

cbuffer PerFrame : register(b0)
{
	float enableHDR : packoffset(c0.x);
	float paperWhite : packoffset(c0.y);
	float peakNits : packoffset(c0.z);
	float skipUIComposite : packoffset(c0.w);
	float uiBrightness : packoffset(c1.x);
	float isSceneLinear : packoffset(c1.y);
	float isMainOrLoadingMenu : packoffset(c1.z);
	float fgTweenMenuMidAlphaBoost : packoffset(c1.w);  ///< TweenMenu: soften AA band when compositing here (UIBrightnessCS skips while paused)
	float previewSDR : packoffset(c2.x);                ///< 1.0 = emit gamma 2.2 SDR (crop preview) instead of PQ HDR10
	float applyAutoHDR : packoffset(c2.y);              ///< 1.0 = expand SDR tonemap (Effects11 or PP SDR+AutoHDR) into HDR
}

[numthreads(8, 8, 1)] void main(uint3 dispatchID : SV_DispatchThreadID) {
	uint width, height;
	HDROutput.GetDimensions(width, height);
	if (dispatchID.x >= width || dispatchID.y >= height)
		return;

	float4 scene = SceneTex[dispatchID.xy];
	float4 ui = UITex[dispatchID.xy];

	bool hdrEnabled = enableHDR > 0.5;
	bool skipUI = skipUIComposite > 0.5;
	bool isMainLoading = isMainOrLoadingMenu > 0.5;
	bool postProcessOutput = SharedData::TonemapOwner == SharedData::TonemapOwnerPostProcessing && !isMainLoading;

	float3 finalColor;

	if (hdrEnabled) {
		bool sceneIsLinear = isSceneLinear > 0.5 || postProcessOutput;

		if (applyAutoHDR > 0.5) {
			float3 outputColor = sceneIsLinear ? scene.xyz : TransferFunctions::SignedGamma22ToLinear(scene.xyz);
			outputColor = DisplayMapping::PumboAutoHDR(outputColor, peakNits, paperWhite, 2.75, 1.0);
			scene.xyz = sceneIsLinear ? outputColor : TransferFunctions::LinearToSignedGamma22(outputColor);
		}

		// Scene colour space here: BT.2020 when Post Processing tonemapped, BT.709 otherwise.
		// Linear Lighting and Post Processing output linear light (1.0 = paper white); without
		// them ISHDR output is gamma 2.2-encoded.
		float3 compositedColorLinear;

		bool hasUI = !skipUI && (ui.a > 0.0 || any(ui.rgb > 0.0));
		if (!hasUI) {
			compositedColorLinear = sceneIsLinear ? max(0.0, scene.rgb) : TransferFunctions::SignedGamma22ToLinear(scene.rgb);
		} else {
			// Vanilla UI and ImGui are premultiplied gamma 2.2 BT.709, authored for the gamma-space
			// blend SDR output performs. Blend there for every scene encoding: a linear-light blend
			// lets several times more scene through translucent panels and AA edges, washing the
			// UI out. Signed gamma keeps HDR highlights and out-of-709 scene colours intact.
			float3 sceneGamma22 = scene.rgb;
			if (sceneIsLinear) {
				float3 sceneLinear = max(0.0, scene.rgb);
				if (postProcessOutput)
					sceneLinear = Color::BT2020ToBT709(sceneLinear);
				sceneGamma22 = TransferFunctions::LinearToSignedGamma22(sceneLinear);
			}

			float3 uiGamma22 = max(0.0, ui.rgb);
			if (!isMainLoading) {  // UI and scene can't be separated in main menu or loading screen
				// scale UI brightness (multiplier based on paperWhite)
				float3 uiLinear = TransferFunctions::Gamma22ToLinear(uiGamma22);
				uiLinear *= uiBrightness;
				uiGamma22 = TransferFunctions::LinearToGamma22(uiLinear);
			}
#if 0
            if (fgTweenMenuMidAlphaBoost > 0.5 && ui.a > 1e-3) {
                float midBand = smoothstep(0.3, 0.35, ui.a) * (1.0 - smoothstep(0.55, 0.6, ui.a));
                const float fgMidAlphaBoost = 0.12;
                ui.a = saturate(ui.a + midBand * fgMidAlphaBoost);
            }
#endif

			float3 compositedColorGamma22 = uiGamma22 + sceneGamma22 * (1.0 - ui.a);
			compositedColorLinear = TransferFunctions::SignedGamma22ToLinear(compositedColorGamma22);
			if (postProcessOutput)
				compositedColorLinear = Color::BT709ToBT2020(compositedColorLinear);
		}

		if (previewSDR > 0.5) {
			// Crop preview lives in the SDR menu buffer: emit gamma 2.2 instead of PQ.
			if (postProcessOutput)
				compositedColorLinear = Color::BT2020ToBT709(compositedColorLinear);
			finalColor = saturate(TransferFunctions::LinearToGamma22(max(0.0, compositedColorLinear)));
		} else {
			if (!postProcessOutput)
				compositedColorLinear = Color::BT709ToBT2020(compositedColorLinear);
			finalColor = Color::pq::Encode(max(0.0, compositedColorLinear), paperWhite);

			finalColor = saturate(finalColor);
		}
	} else {
		float3 sceneGamma22 = scene.rgb;

		if (skipUI) {
			finalColor = sceneGamma22;
		} else {
			finalColor = ui.rgb + sceneGamma22 * (1.0 - ui.a);
		}

		finalColor = saturate(finalColor);
	}

	HDROutput[dispatchID.xy] = float4(finalColor, 1.0);
}
