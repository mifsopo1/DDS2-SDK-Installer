#include "OceanologyWaterMeshComponent.h"

#include "Engine/Engine.h"
#include "HAL/IConsoleManager.h"
#include "Materials/Material.h"
#include "PrimitiveSceneProxy.h"
#include "PrimitiveViewRelevance.h"
#include "SceneManagement.h"
#include "UObject/UObjectIterator.h"

// modkit: the Oceanology plugin shipped with DDS2 is paid Marketplace content and its source is not in the SDK -
// everything here is a linkable stub, so water simply does not render in the cooked editor. What the cooked map
// *does* still carry is the placed water actors with their real world transforms (the infinite ocean sits at
// Z=900; the lakes at 1235-3425). This draws a grid at that height so the water level is visible and editable
// content can be lined up against it. It is a locator, not a substitute for the real water surface.
static int32 GOceanologyDrawWaterSurface = 0;

// modkit: CreateSceneProxy() is only called when a component's render state is built, so flipping the cvar alone
// would do nothing to components that are already registered - it would look broken. Force every water component
// to rebuild its proxy whenever the value changes.
static void OnOceanologyDrawWaterSurfaceChanged(IConsoleVariable* /*Variable*/)
{
	for (TObjectIterator<UOceanologyWaterMeshComponent> It; It; ++It)
	{
		if (It->IsRegistered())
		{
			It->MarkRenderStateDirty();
		}
	}
}

static FAutoConsoleVariableRef CVarOceanologyDrawWaterSurface(
	TEXT("oceanology.modkit.DrawWaterSurface"),
	GOceanologyDrawWaterSurface,
	TEXT("modkit: draw a debug grid at the water surface of every Oceanology water component (ocean and lakes). ")
	TEXT("The real plugin is not present, so this only shows where the water level is. 0=off (default), 1=on."),
	FConsoleVariableDelegate::CreateStatic(&OnOceanologyDrawWaterSurfaceChanged),
	ECVF_Default);

// Used when QuadTreeSettings is empty, which it is for the infinite ocean (it has no finite extent to store).
// 250000cm each way covers IslaSombra, whose landscape spans roughly -201600..201600.
static float GOceanologyDebugSurfaceExtent = 250000.0f;
static FAutoConsoleVariableRef CVarOceanologyDebugSurfaceExtent(
	TEXT("oceanology.modkit.DebugSurfaceExtent"),
	GOceanologyDebugSurfaceExtent,
	TEXT("modkit: half-extent in cm of the debug water grid, used when the component's QuadTreeSettings carries no extent."),
	ECVF_Default);

static float GOceanologyDebugSurfaceGridSpacing = 5000.0f;
static FAutoConsoleVariableRef CVarOceanologyDebugSurfaceGridSpacing(
	TEXT("oceanology.modkit.DebugSurfaceGridSpacing"),
	GOceanologyDebugSurfaceGridSpacing,
	TEXT("modkit: spacing in cm between lines of the debug water grid."),
	ECVF_Default);

namespace
{
	// modkit: draws the water plane as a grid of lines at local Z=0. Lines rather than a solid surface on purpose -
	// a solid plane would hide the terrain underneath it, and the point of this is to see where water sits
	// *relative to* the landscape.
	class FOceanologyDebugWaterSceneProxy final : public FPrimitiveSceneProxy
	{
	public:
		FOceanologyDebugWaterSceneProxy(const UOceanologyWaterMeshComponent* InComponent, float InHalfExtent)
			: FPrimitiveSceneProxy(InComponent)
			, HalfExtent(InHalfExtent)
			// Lakes are small and sit inland; the ocean is huge. Colour them apart so they are distinguishable.
			, SurfaceColor(InHalfExtent > 100000.0f ? FLinearColor(0.0f, 0.45f, 1.0f) : FLinearColor(0.0f, 0.9f, 0.8f))
		{
			bWillEverBeLit = false;
		}

		virtual SIZE_T GetTypeHash() const override
		{
			static SIZE_T UniquePointer;
			return reinterpret_cast<SIZE_T>(&UniquePointer);
		}

		virtual uint32 GetMemoryFootprint() const override
		{
			return sizeof(*this) + GetAllocatedSize();
		}

		virtual FPrimitiveViewRelevance GetViewRelevance(const FSceneView* View) const override
		{
			FPrimitiveViewRelevance Result;
			// Debug-only: never contributes to the base pass, shadows or any buffer the renderer reads back.
			Result.bDrawRelevance = IsShown(View) && GOceanologyDrawWaterSurface != 0;
			Result.bDynamicRelevance = true;
			Result.bShadowRelevance = false;
			Result.bEditorPrimitiveRelevance = false;
			return Result;
		}

		virtual void GetDynamicMeshElements(
			const TArray<const FSceneView*>& Views,
			const FSceneViewFamily& ViewFamily,
			uint32 VisibilityMap,
			FMeshElementCollector& Collector) const override
		{
			if (GOceanologyDrawWaterSurface == 0)
			{
				return;
			}

			// modkit: the configured spacing is sized for the ocean (50m lines over 2.5km). The lakes are tiny by
			// comparison - their QuadTreeSettings is TileSize 150 x ExtentInTiles 6, i.e. 9m across - so a fixed
			// 50m spacing draws no lines inside one at all and they look like they are simply not rendering.
			// Scale the spacing down for small bodies so every surface gets a usable grid.
			const float Spacing = FMath::Max(FMath::Min(GOceanologyDebugSurfaceGridSpacing, HalfExtent / 8.0f), 1.0f);
			const int32 NumLines = FMath::Clamp(FMath::CeilToInt((HalfExtent * 2.0f) / Spacing), 1, 512);
			const FMatrix& LocalToWorld = GetLocalToWorld();

			for (int32 ViewIndex = 0; ViewIndex < Views.Num(); ++ViewIndex)
			{
				if (!(VisibilityMap & (1 << ViewIndex)))
				{
					continue;
				}

				FPrimitiveDrawInterface* PDI = Collector.GetPDI(ViewIndex);

				for (int32 LineIndex = 0; LineIndex <= NumLines; ++LineIndex)
				{
					const float Alpha = static_cast<float>(LineIndex) / static_cast<float>(NumLines);
					const float Offset = FMath::Lerp(-HalfExtent, HalfExtent, Alpha);

					// Local Z=0 is the water surface; the component's own transform carries the real world height.
					PDI->DrawLine(
						LocalToWorld.TransformPosition(FVector(Offset, -HalfExtent, 0.0)),
						LocalToWorld.TransformPosition(FVector(Offset, HalfExtent, 0.0)),
						SurfaceColor, SDPG_World, 0.0f, 0.0f, true);

					PDI->DrawLine(
						LocalToWorld.TransformPosition(FVector(-HalfExtent, Offset, 0.0)),
						LocalToWorld.TransformPosition(FVector(HalfExtent, Offset, 0.0)),
						SurfaceColor, SDPG_World, 0.0f, 0.0f, true);
				}
			}
		}

	private:
		float HalfExtent;
		FLinearColor SurfaceColor;
	};
}

UOceanologyWaterMeshComponent::UOceanologyWaterMeshComponent(const FObjectInitializer& ObjectInitializer) : Super(ObjectInitializer) {
    this->bAutoActivate = true;
    this->bHasPerInstanceHitProxies = true;
    this->WaterMaterialInstance = NULL;
    this->WaterFarDistanceMaterialInstance = NULL;
}

bool UOceanologyWaterMeshComponent::IsEnabled() const {
    return false;
}

// modkit: enumerate every water body with its real world height and size. The plugin cannot render water here,
// but the cooked map still carries the placed actors, so this at least tells you where the water *is* -
// answering "what is the sea level" and "where are the lakes" without hunting through the outliner.
static FAutoConsoleCommand GOceanologyListWaterBodiesCmd(
	TEXT("oceanology.modkit.ListWaterBodies"),
	TEXT("modkit: log every Oceanology water component in the loaded world - world location, surface Z and extent."),
	FConsoleCommandDelegate::CreateStatic([]()
	{
		int32 Count = 0;
		for (TObjectIterator<UOceanologyWaterMeshComponent> It; It; ++It)
		{
			UOceanologyWaterMeshComponent* Component = *It;
			if (!Component || !Component->IsRegistered())
			{
				continue;
			}

			const FVector Location = Component->GetComponentLocation();
			const float HalfExtent = Component->GetDebugSurfaceHalfExtent();
			const float Scale = Component->GetComponentScale().GetMax();

			UE_LOG(LogTemp, Display, TEXT("[modkit] water #%d: %s | surface Z=%.0f | location=(%.0f, %.0f) | half-extent=%.0fcm (x%.2f scale)"),
				++Count,
				*GetNameSafe(Component->GetOwner()),
				Location.Z, Location.X, Location.Y,
				HalfExtent, Scale);
		}

		if (Count == 0)
		{
			UE_LOG(LogTemp, Warning, TEXT("[modkit] ListWaterBodies: no registered Oceanology water components (is a map with water loaded?)"));
		}
		else
		{
			UE_LOG(LogTemp, Display, TEXT("[modkit] ListWaterBodies: %d water component(s). Rivers are NOT listed - Riverology builds its ")
				TEXT("geometry from a construction script that is not present, so cooked river cells contain zero SplineMeshComponents."), Count);
		}
	}));

float UOceanologyWaterMeshComponent::GetDebugSurfaceHalfExtent() const
{
	// QuadTreeSettings is populated for the finite water bodies (lakes). The infinite ocean leaves it at zero,
	// because it has no finite extent to describe - fall back to the cvar there.
	const float TileExtent = QuadTreeSettings.TileSize * FMath::Max(QuadTreeSettings.ExtentInTiles.X, QuadTreeSettings.ExtentInTiles.Y);
	return TileExtent > 0.0f ? (TileExtent * 0.5f) : GOceanologyDebugSurfaceExtent;
}

FPrimitiveSceneProxy* UOceanologyWaterMeshComponent::CreateSceneProxy()
{
	if (GOceanologyDrawWaterSurface == 0)
	{
		return nullptr;
	}

	return new FOceanologyDebugWaterSceneProxy(this, GetDebugSurfaceHalfExtent());
}

FBoxSphereBounds UOceanologyWaterMeshComponent::CalcBounds(const FTransform& LocalToWorld) const
{
	// Flat, but give it a little Z so the bounds are never degenerate.
	const float HalfExtent = GetDebugSurfaceHalfExtent();
	const FBox LocalBox(FVector(-HalfExtent, -HalfExtent, -1.0), FVector(HalfExtent, HalfExtent, 1.0));
	return FBoxSphereBounds(LocalBox).TransformBy(LocalToWorld);
}

void UOceanologyWaterMeshComponent::GetUsedMaterials(TArray<UMaterialInterface*>& OutMaterials, bool bGetDebugMaterials) const
{
	// The debug grid is drawn with PDI lines and uses no material. Reporting none keeps this component out of
	// material-completeness checks, which would otherwise flag the null WaterMaterialInstance.
}
