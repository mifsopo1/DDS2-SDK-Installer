#pragma once
#include "CoreMinimal.h"
#include "Components/MeshComponent.h"
#include "OceanologyWaterQuadTreeSettings.h"
#include "OceanologyWaterMeshComponent.generated.h"

class UMaterialInstanceDynamic;
class UMaterialInterface;

UCLASS(Blueprintable, EditInlineNew, ClassGroup=Custom, meta=(BlueprintSpawnableComponent))
class OCEANOLOGY_PLUGIN_API UOceanologyWaterMeshComponent : public UMeshComponent {
    GENERATED_BODY()
public:
    UPROPERTY(BlueprintReadWrite, EditAnywhere, meta=(AllowPrivateAccess=true))
    FOceanologyWaterQuadTreeSettings QuadTreeSettings;
    
    UPROPERTY(BlueprintReadWrite, EditAnywhere, NonPIEDuplicateTransient, TextExportTransient, Transient, meta=(AllowPrivateAccess=true))
    UMaterialInstanceDynamic* WaterMaterialInstance;
    
    UPROPERTY(BlueprintReadWrite, EditAnywhere, NonPIEDuplicateTransient, TextExportTransient, Transient, meta=(AllowPrivateAccess=true))
    UMaterialInstanceDynamic* WaterFarDistanceMaterialInstance;
    
private:
    UPROPERTY(BlueprintReadWrite, EditAnywhere, NonPIEDuplicateTransient, TextExportTransient, Transient, meta=(AllowPrivateAccess=true))
    TSet<UMaterialInterface*> UsedMaterials;
    
public:
    UOceanologyWaterMeshComponent(const FObjectInitializer& ObjectInitializer);

    UFUNCTION(BlueprintCallable, BlueprintPure)
    bool IsEnabled() const;

    // modkit: this component is a header-only stub. The real Oceanology plugin is paid Marketplace content whose
    // source was never shipped with the game, so there is no water rendering to recover here. The cooked map does
    // still carry the placed water actors with their real transforms, so we can at least draw where the surface
    // *is*: a grid at the component's own Z, sized from QuadTreeSettings.
    // Off by default; enable with "oceanology.modkit.DrawWaterSurface 1".
    virtual FPrimitiveSceneProxy* CreateSceneProxy() override;
    virtual FBoxSphereBounds CalcBounds(const FTransform& LocalToWorld) const override;
    virtual void GetUsedMaterials(TArray<UMaterialInterface*>& OutMaterials, bool bGetDebugMaterials) const override;

    // Half-extent in cm of the debug surface, from QuadTreeSettings when it is populated.
    float GetDebugSurfaceHalfExtent() const;
};

